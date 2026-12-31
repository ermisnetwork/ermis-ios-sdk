//
// Copyright 2026 Ermis Inc.
//

import Combine
import Foundation

/// Sanitized client and SDK version metadata attached to Ermis HTTP requests.
///
/// Strictly separates `sdkVersion` (`X-Ermis-Sdk-Version`) from the host application's
/// semantic version (`X-Ermis-Client-Version`) and positive monotonic build (`X-Ermis-Client-Build`).
/// Never substitutes `sdkVersion` for host app version or build, and never hardcodes any store URL.
public struct ErmisClientVersionMetadata: Equatable, Hashable, Sendable {
    public static let platformHeaderName = "X-Ermis-Client-Platform"
    public static let clientVersionHeaderName = "X-Ermis-Client-Version"
    public static let clientBuildHeaderName = "X-Ermis-Client-Build"
    public static let sdkVersionHeaderName = "X-Ermis-Sdk-Version"

    public static let defaultPlatform = "ios"
    public static let defaultSdkVersion = "1.0.0"

    private static let maxVersionBytes = 32
    private static let maxBuildBytes = 20

    /// Platform identifier sent via `X-Ermis-Client-Platform` (defaults to `"ios"`).
    public let platform: String
    /// Host app semantic version sent via `X-Ermis-Client-Version`, or `nil` when absent/invalid.
    public let clientVersion: String?
    /// Host app positive numeric build sent via `X-Ermis-Client-Build` (`> 0`), or `nil` when absent/invalid.
    public let clientBuild: UInt64?
    /// SDK library version sent via `X-Ermis-Sdk-Version` (never substituted for host app version/build).
    public let sdkVersion: String?

    public init(
        platform: String = ErmisClientVersionMetadata.defaultPlatform,
        clientVersion: String? = nil,
        clientBuild: UInt64? = nil,
        sdkVersion: String? = ErmisClientVersionMetadata.defaultSdkVersion
    ) {
        self.platform = Self.sanitizeSafeToken(platform, maxLength: Self.maxVersionBytes) ?? Self.defaultPlatform
        self.clientVersion = clientVersion.flatMap { Self.sanitizeSafeToken($0, maxLength: Self.maxVersionBytes) }
        self.clientBuild = clientBuild.flatMap { $0 > 0 ? $0 : nil }
        self.sdkVersion = sdkVersion.flatMap { Self.sanitizeSafeToken($0, maxLength: Self.maxVersionBytes) }
    }

    /// Resolves host app metadata from explicit overrides or the provided bundle `infoDictionary`
    /// (`Bundle.main.infoDictionary` by default), keeping `sdkVersion` strictly isolated.
    public static func resolve(
        explicitClientVersion: String? = nil,
        explicitClientBuild: UInt64? = nil,
        explicitSdkVersion: String? = defaultSdkVersion,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        platform: String = defaultPlatform
    ) -> ErmisClientVersionMetadata {
        let resolvedClientVersion: String?
        if let explicitClientVersion {
            resolvedClientVersion = sanitizeSafeToken(explicitClientVersion, maxLength: maxVersionBytes)
        } else {
            let bundleShortVersion = infoDictionary?["CFBundleShortVersionString"] as? String
            resolvedClientVersion = bundleShortVersion.flatMap { sanitizeSafeToken($0, maxLength: maxVersionBytes) }
        }

        let resolvedClientBuild: UInt64?
        if let explicitClientBuild {
            resolvedClientBuild = explicitClientBuild > 0 ? explicitClientBuild : nil
        } else {
            resolvedClientBuild = parsePositiveBuild(from: infoDictionary?["CFBundleVersion"])
        }

        let resolvedSdkVersion = explicitSdkVersion.flatMap {
            sanitizeSafeToken($0, maxLength: maxVersionBytes)
        }

        return ErmisClientVersionMetadata(
            platform: platform,
            clientVersion: resolvedClientVersion,
            clientBuild: resolvedClientBuild,
            sdkVersion: resolvedSdkVersion
        )
    }

    /// Applies the configured version headers to an outbound `URLRequest`.
    func applyHeaders(to request: inout URLRequest) {
        request.setValue(platform, forHTTPHeaderField: Self.platformHeaderName)
        if let clientVersion {
            request.setValue(clientVersion, forHTTPHeaderField: Self.clientVersionHeaderName)
        }
        if let clientBuild, clientBuild > 0 {
            request.setValue(String(clientBuild), forHTTPHeaderField: Self.clientBuildHeaderName)
        }
        if let sdkVersion {
            request.setValue(sdkVersion, forHTTPHeaderField: Self.sdkVersionHeaderName)
        }
    }

    /// Parses a positive integer build number (`UInt64 > 0`, ASCII digits only, `<= 20` bytes).
    public static func parsePositiveBuild(from rawValue: Any?) -> UInt64? {
        if let stringValue = rawValue as? String {
            return parsePositiveBuild(fromString: stringValue)
        }
        if let numberValue = rawValue as? NSNumber {
            // Reject booleans (`CFBoolean`) and floating-point values.
            if CFGetTypeID(numberValue) == CFBooleanGetTypeID() {
                return nil
            }
            let rawString = numberValue.stringValue
            return parsePositiveBuild(fromString: rawString)
        }
        return nil
    }

    static func parsePositiveBuild(fromString rawValue: String) -> UInt64? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxBuildBytes else {
            return nil
        }
        guard trimmed.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else {
            return nil
        }
        guard let parsed = UInt64(trimmed), parsed > 0 else {
            return nil
        }
        return parsed
    }

    /// Validates safe ASCII header token (`[A-Za-z0-9._+-]`, non-empty, `<= maxLength` bytes).
    static func sanitizeSafeToken(_ rawValue: String, maxLength: Int) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxLength else {
            return nil
        }
        let isValid = trimmed.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57)     // 0-9
            || (byte >= 65 && byte <= 90)  // A-Z
            || (byte >= 97 && byte <= 122) // a-z
            || byte == 46                  // .
            || byte == 95                  // _
            || byte == 43                  // +
            || byte == 45                  // -
        }
        return isValid ? trimmed : nil
    }
}

/// Update action evaluated by Bellboy's client version policy (`GET /v1/capabilities` or `HTTP 426`).
public enum ClientUpdateAction: Equatable, Hashable, Sendable, Decodable {
    case none
    case softUpdate
    case forceUpdate
    case hardReload
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .none:
            return "none"
        case .softUpdate:
            return "soft_update"
        case .forceUpdate:
            return "force_update"
        case .hardReload:
            return "hard_reload"
        case .unknown(let raw):
            return raw
        }
    }

    /// Bounded, privacy-safe token suitable for structured diagnostics.
    var logToken: String {
        switch self {
        case .none:
            return "none"
        case .softUpdate:
            return "soft_update"
        case .forceUpdate:
            return "force_update"
        case .hardReload:
            return "hard_reload"
        case .unknown:
            return "unknown"
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "none":
            self = .none
        case "soft_update":
            self = .softUpdate
        case "force_update":
            self = .forceUpdate
        case "hard_reload":
            self = .hardReload
        default:
            self = .unknown(rawValue)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }
}

/// Additive `client_version` policy payload returned by `GET /v1/capabilities`.
public struct ClientVersionPolicyPayload: Decodable, Equatable, Hashable, Sendable {
    public static let defaultCheckIntervalSeconds: UInt64 = 900

    public let platform: String
    public let receivedVersion: String?
    public let receivedBuild: UInt64?
    public let minVersion: String?
    public let minBuild: UInt64?
    public let latestVersion: String?
    public let latestBuild: UInt64?
    public let updateAction: ClientUpdateAction
    public let reloadStrategy: String?
    public let storeURL: String?
    public let releaseNotesURL: String?
    public let message: String?
    public let checkIntervalSeconds: UInt64

    public init(
        platform: String,
        receivedVersion: String? = nil,
        receivedBuild: UInt64? = nil,
        minVersion: String? = nil,
        minBuild: UInt64? = nil,
        latestVersion: String? = nil,
        latestBuild: UInt64? = nil,
        updateAction: ClientUpdateAction = .none,
        reloadStrategy: String? = nil,
        storeURL: String? = nil,
        releaseNotesURL: String? = nil,
        message: String? = nil,
        checkIntervalSeconds: UInt64 = ClientVersionPolicyPayload.defaultCheckIntervalSeconds
    ) {
        self.platform = platform
        self.receivedVersion = receivedVersion
        self.receivedBuild = receivedBuild.flatMap { $0 > 0 ? $0 : nil }
        self.minVersion = minVersion
        self.minBuild = minBuild.flatMap { $0 > 0 ? $0 : nil }
        self.latestVersion = latestVersion
        self.latestBuild = latestBuild.flatMap { $0 > 0 ? $0 : nil }
        self.updateAction = updateAction
        self.reloadStrategy = reloadStrategy
        self.storeURL = storeURL
        self.releaseNotesURL = releaseNotesURL
        self.message = message
        self.checkIntervalSeconds = checkIntervalSeconds > 0
            ? checkIntervalSeconds
            : Self.defaultCheckIntervalSeconds
    }

    enum CodingKeys: String, CodingKey {
        case platform
        case receivedVersion = "received_version"
        case receivedBuild = "received_build"
        case minVersion = "min_version"
        case minBuild = "min_build"
        case latestVersion = "latest_version"
        case latestBuild = "latest_build"
        case updateAction = "update_action"
        case reloadStrategy = "reload_strategy"
        case storeURL = "store_url"
        case releaseNotesURL = "release_notes_url"
        case message
        case checkIntervalSeconds = "check_interval_seconds"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        platform = try container.decodeIfPresent(String.self, forKey: .platform) ?? "unknown"
        receivedVersion = try container.decodeIfPresent(String.self, forKey: .receivedVersion)
        receivedBuild = (try container.decodeIfPresent(UInt64.self, forKey: .receivedBuild))
            .flatMap { $0 > 0 ? $0 : nil }
        minVersion = try container.decodeIfPresent(String.self, forKey: .minVersion)
        minBuild = (try container.decodeIfPresent(UInt64.self, forKey: .minBuild))
            .flatMap { $0 > 0 ? $0 : nil }
        latestVersion = try container.decodeIfPresent(String.self, forKey: .latestVersion)
        latestBuild = (try container.decodeIfPresent(UInt64.self, forKey: .latestBuild))
            .flatMap { $0 > 0 ? $0 : nil }
        if let rawAction = try container.decodeIfPresent(String.self, forKey: .updateAction) {
            updateAction = ClientUpdateAction(rawValue: rawAction)
        } else {
            updateAction = .none
        }
        reloadStrategy = try container.decodeIfPresent(String.self, forKey: .reloadStrategy)
        storeURL = try container.decodeIfPresent(String.self, forKey: .storeURL)
        releaseNotesURL = try container.decodeIfPresent(String.self, forKey: .releaseNotesURL)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        let interval = try container.decodeIfPresent(UInt64.self, forKey: .checkIntervalSeconds)
            ?? Self.defaultCheckIntervalSeconds
        checkIntervalSeconds = interval > 0 ? interval : Self.defaultCheckIntervalSeconds
    }
}

/// Payload returned by Bellboy when HTTP `426 Upgrade Required` is enforced
/// (`reason == "client_upgrade_required"`).
public struct ClientUpgradeRequiredPayload: Decodable, Equatable, Hashable, Sendable {
    public static let expectedReason = "client_upgrade_required"

    public let code: Int
    public let reason: String
    public let platform: String
    public let minVersion: String?
    public let minBuild: UInt64?
    public let updateAction: ClientUpdateAction
    public let reloadStrategy: String?
    public let storeURL: String?
    public let releaseNotesURL: String?
    public let message: String?

    public init(
        code: Int = 426,
        reason: String = ClientUpgradeRequiredPayload.expectedReason,
        platform: String,
        minVersion: String? = nil,
        minBuild: UInt64? = nil,
        updateAction: ClientUpdateAction = .forceUpdate,
        reloadStrategy: String? = nil,
        storeURL: String? = nil,
        releaseNotesURL: String? = nil,
        message: String? = nil
    ) {
        self.code = code
        self.reason = reason
        self.platform = platform
        self.minVersion = minVersion
        self.minBuild = minBuild.flatMap { $0 > 0 ? $0 : nil }
        self.updateAction = updateAction
        self.reloadStrategy = reloadStrategy
        self.storeURL = storeURL
        self.releaseNotesURL = releaseNotesURL
        self.message = message
    }

    enum CodingKeys: String, CodingKey {
        case code
        case reason
        case platform
        case minVersion = "min_version"
        case minBuild = "min_build"
        case updateAction = "update_action"
        case reloadStrategy = "reload_strategy"
        case storeURL = "store_url"
        case releaseNotesURL = "release_notes_url"
        case message
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decodeIfPresent(Int.self, forKey: .code) ?? 426
        reason = try container.decode(String.self, forKey: .reason)
        platform = try container.decodeIfPresent(String.self, forKey: .platform) ?? "unknown"
        minVersion = try container.decodeIfPresent(String.self, forKey: .minVersion)
        minBuild = (try container.decodeIfPresent(UInt64.self, forKey: .minBuild))
            .flatMap { $0 > 0 ? $0 : nil }
        if let rawAction = try container.decodeIfPresent(String.self, forKey: .updateAction) {
            updateAction = ClientUpdateAction(rawValue: rawAction)
        } else {
            updateAction = .forceUpdate
        }
        reloadStrategy = try container.decodeIfPresent(String.self, forKey: .reloadStrategy)
        storeURL = try container.decodeIfPresent(String.self, forKey: .storeURL)
        releaseNotesURL = try container.decodeIfPresent(String.self, forKey: .releaseNotesURL)
        message = try container.decodeIfPresent(String.self, forKey: .message)
    }

    /// Decodes `data` into `ClientUpgradeRequiredPayload` only if `reason == "client_upgrade_required"`.
    public static func decodeIfMatching(from data: Data) -> ClientUpgradeRequiredPayload? {
        guard !data.isEmpty,
              let payload = try? JSONDecoder.default.decode(ClientUpgradeRequiredPayload.self, from: data),
              payload.reason == expectedReason else {
            return nil
        }
        return payload
    }
}

/// Origin of a `ClientUpdatePolicy` evaluation.
public enum ClientUpdatePolicySource: String, Equatable, Hashable, Sendable {
    case capabilities
    case http426 = "http_426"
}

/// Unified, host-app-consumable client version update policy mapped from either
/// `GET /v1/capabilities` (`client_version`) or `HTTP 426 Upgrade Required` (`client_upgrade_required`).
///
/// The SDK emits this typed value without ever presenting UI or hardcoding any host App Store URL.
public struct ClientUpdatePolicy: Equatable, Hashable, Sendable {
    public let source: ClientUpdatePolicySource
    public let platform: String
    public let action: ClientUpdateAction
    public let receivedVersion: String?
    public let receivedBuild: UInt64?
    public let minVersion: String?
    public let minBuild: UInt64?
    public let latestVersion: String?
    public let latestBuild: UInt64?
    public let reloadStrategy: String?
    /// Validated external store URL (`https`, `http`, `itms-apps`, `itms-appss`), or `nil` when missing/unsafe.
    public let storeURL: URL?
    /// Trimmed raw store URL string from server payload, if non-empty.
    public let rawStoreURL: String?
    /// Validated external release notes URL (`https`, `http`), or `nil` when missing/unsafe.
    public let releaseNotesURL: URL?
    /// Trimmed raw release notes URL string from server payload, if non-empty.
    public let rawReleaseNotesURL: String?
    public let message: String?
    public let checkIntervalSeconds: UInt64

    public var requiresForceUpdate: Bool {
        action == .forceUpdate
    }

    public var suggestsSoftUpdate: Bool {
        action == .softUpdate
    }

    public init(
        source: ClientUpdatePolicySource,
        platform: String,
        action: ClientUpdateAction,
        receivedVersion: String? = nil,
        receivedBuild: UInt64? = nil,
        minVersion: String? = nil,
        minBuild: UInt64? = nil,
        latestVersion: String? = nil,
        latestBuild: UInt64? = nil,
        reloadStrategy: String? = nil,
        storeURL: String? = nil,
        releaseNotesURL: String? = nil,
        message: String? = nil,
        checkIntervalSeconds: UInt64 = ClientVersionPolicyPayload.defaultCheckIntervalSeconds
    ) {
        self.source = source
        self.platform = platform
        self.action = action
        self.receivedVersion = Self.trimmedNonEmpty(receivedVersion)
        self.receivedBuild = receivedBuild.flatMap { $0 > 0 ? $0 : nil }
        self.minVersion = Self.trimmedNonEmpty(minVersion)
        self.minBuild = minBuild.flatMap { $0 > 0 ? $0 : nil }
        self.latestVersion = Self.trimmedNonEmpty(latestVersion)
        self.latestBuild = latestBuild.flatMap { $0 > 0 ? $0 : nil }
        self.reloadStrategy = Self.trimmedNonEmpty(reloadStrategy)
        let normalizedStore = Self.trimmedNonEmpty(storeURL)
        self.rawStoreURL = normalizedStore
        self.storeURL = Self.parseSafeExternalURL(
            normalizedStore,
            allowedSchemes: ["https", "http", "itms-apps", "itms-appss"]
        )
        let normalizedReleaseNotes = Self.trimmedNonEmpty(releaseNotesURL)
        self.rawReleaseNotesURL = normalizedReleaseNotes
        self.releaseNotesURL = Self.parseSafeExternalURL(
            normalizedReleaseNotes,
            allowedSchemes: ["https", "http"]
        )
        self.message = Self.trimmedNonEmpty(message)
        self.checkIntervalSeconds = checkIntervalSeconds > 0
            ? checkIntervalSeconds
            : ClientVersionPolicyPayload.defaultCheckIntervalSeconds
    }

    public init(capabilities payload: ClientVersionPolicyPayload) {
        self.init(
            source: .capabilities,
            platform: payload.platform,
            action: payload.updateAction,
            receivedVersion: payload.receivedVersion,
            receivedBuild: payload.receivedBuild,
            minVersion: payload.minVersion,
            minBuild: payload.minBuild,
            latestVersion: payload.latestVersion,
            latestBuild: payload.latestBuild,
            reloadStrategy: payload.reloadStrategy,
            storeURL: payload.storeURL,
            releaseNotesURL: payload.releaseNotesURL,
            message: payload.message,
            checkIntervalSeconds: payload.checkIntervalSeconds
        )
    }

    public init(upgradeRequired payload: ClientUpgradeRequiredPayload) {
        self.init(
            source: .http426,
            platform: payload.platform,
            action: payload.updateAction,
            receivedVersion: nil,
            receivedBuild: nil,
            minVersion: payload.minVersion,
            minBuild: payload.minBuild,
            latestVersion: nil,
            latestBuild: nil,
            reloadStrategy: payload.reloadStrategy,
            storeURL: payload.storeURL,
            releaseNotesURL: payload.releaseNotesURL,
            message: payload.message,
            checkIntervalSeconds: ClientVersionPolicyPayload.defaultCheckIntervalSeconds
        )
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func parseSafeExternalURL(_ raw: String?, allowedSchemes: Set<String>) -> URL? {
        guard let raw,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              allowedSchemes.contains(scheme),
              url.host?.isEmpty == false else {
            return nil
        }
        return url
    }
}

/// Cancellable observation handle returned by `ErmisClient.addClientUpdatePolicyObserver`.
/// Automatically unregisters on `deinit`.
public final class ClientUpdatePolicyObservationToken {
    private let lock = NSLock()
    private var onCancel: (() -> Void)?

    init(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
    }

    deinit {
        cancel()
    }

    public func cancel() {
        lock.lock()
        let action = onCancel
        onCancel = nil
        lock.unlock()
        action?()
    }
}

/// Thread-safe broadcaster for `ClientUpdatePolicy` updates supporting both Combine and
/// non-Combine closure/observer host apps without holding locks during delivery.
final class ClientUpdatePolicyStore {
    private let lock = NSLock()
    private let emitQueue = DispatchQueue(label: "network.ermis.client-update-policy")
    private var currentValue: ClientUpdatePolicy?
    private let subject = CurrentValueSubject<ClientUpdatePolicy?, Never>(nil)
    private var singleSlotCallback: ((ClientUpdatePolicy?) -> Void)?
    private var observers: [UUID: (ClientUpdatePolicy?) -> Void] = [:]

    var current: ClientUpdatePolicy? {
        lock.lock()
        defer { lock.unlock() }
        return currentValue
    }

    var publisher: AnyPublisher<ClientUpdatePolicy?, Never> {
        subject.eraseToAnyPublisher()
    }

    var onPolicyChanged: ((ClientUpdatePolicy?) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return singleSlotCallback
        }
        set {
            lock.lock()
            singleSlotCallback = newValue
            lock.unlock()
        }
    }

    func update(_ policy: ClientUpdatePolicy?) {
        emitQueue.sync {
            let singleCallback: ((ClientUpdatePolicy?) -> Void)?
            let callbacks: [(ClientUpdatePolicy?) -> Void]
            lock.lock()
            if currentValue == policy {
                lock.unlock()
                return
            }
            currentValue = policy
            singleCallback = singleSlotCallback
            callbacks = Array(observers.values)
            lock.unlock()

            subject.send(policy)
            singleCallback?(policy)
            for callback in callbacks {
                callback(policy)
            }
        }
    }

    func addObserver(
        deliverCurrent: Bool = true,
        _ handler: @escaping (ClientUpdatePolicy?) -> Void
    ) -> ClientUpdatePolicyObservationToken {
        let id = UUID()
        let snapshot: ClientUpdatePolicy?
        lock.lock()
        observers[id] = handler
        snapshot = currentValue
        lock.unlock()

        if deliverCurrent, let snapshot {
            handler(snapshot)
        }

        return ClientUpdatePolicyObservationToken { [weak self] in
            self?.removeObserver(id)
        }
    }

    private func removeObserver(_ id: UUID) {
        lock.lock()
        observers.removeValue(forKey: id)
        lock.unlock()
    }
}

public extension ClientError {
    /// Typed error thrown when Bellboy rejects a request with `HTTP 426 Upgrade Required`
    /// (`reason == "client_upgrade_required"`).
    class ClientUpgradeRequired: ClientError {
        public let payload: ClientUpgradeRequiredPayload
        public let policy: ClientUpdatePolicy

        public init(payload: ClientUpgradeRequiredPayload) {
            self.payload = payload
            self.policy = ClientUpdatePolicy(upgradeRequired: payload)
            let apiError = ErmisApiError(
                type: .unknown,
                statusCode: payload.code,
                message: payload.message ?? payload.reason,
                reason: payload.reason
            )
            super.init(with: apiError)
        }
    }
}
