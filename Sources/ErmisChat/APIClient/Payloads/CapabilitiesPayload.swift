//
// Copyright 2026 Ermis Inc.
//

import Foundation

/// Public server capability discovery response from `GET /v1/capabilities`.
public struct ServerCapabilitiesPayload: Decodable, Equatable {
    public struct Features: Decodable, Equatable {
        /// When `true`, `POST /channels/{type}/{id}` supports implicit self-leave
        /// (`{"self_remove": true}` plus optional `"reason"`, omitting `"remove_members"`).
        public let selfRemoveImplicit: Bool
        /// When `true`, Bellboy supports `e2ee_invite_join_mode` (`"welcome" | "external_join"`)
        /// on create/update channel & topic, membership-only `add_members`, and `accept_invite` responses (`B04`).
        public let e2eeInviteJoinMode: Bool
        /// When `true`, `GET /v1/e2ee/key_packages/count` returns additive v2 owner health inventory fields
        /// (`usable_count`, `expiring_count`, `expiry_unknown_count`, `earliest_expiry_at`, `pool_status`,
        /// `recommended_action`, `next_check_after_seconds`) (`B05`).
        public let kpHealthV2: Bool
        /// When `true`, `POST /v1/e2ee/channels/{type}/{id}/external_join` `200 OK` returns additive
        /// inline canonical `external_join_receipt` and `acceptance_cursor` fields (`B06`).
        public let inlineExternalJoinReceipt: Bool
        /// When `true`, Bellboy supports the 3 DEC084 Batch External Join endpoints (`B08`):
        /// `POST /v1/e2ee/channels/group_info/batch`, `POST /v1/e2ee/channels/batch_external_join`,
        /// and `POST /v1/e2ee/channels/external_join/receipts/batch`.
        public let batchExternalJoin: Bool

        public init(
            selfRemoveImplicit: Bool = false,
            e2eeInviteJoinMode: Bool = false,
            kpHealthV2: Bool = false,
            inlineExternalJoinReceipt: Bool = false,
            batchExternalJoin: Bool = false
        ) {
            self.selfRemoveImplicit = selfRemoveImplicit
            self.e2eeInviteJoinMode = e2eeInviteJoinMode
            self.kpHealthV2 = kpHealthV2
            self.inlineExternalJoinReceipt = inlineExternalJoinReceipt
            self.batchExternalJoin = batchExternalJoin
        }

        enum CodingKeys: String, CodingKey {
            case selfRemoveImplicit = "self_remove_implicit"
            case e2eeInviteJoinMode = "e2ee_invite_join_mode"
            case kpHealthV2 = "kp_health_v2"
            case inlineExternalJoinReceipt = "inline_external_join_receipt"
            case batchExternalJoin = "batch_external_join"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            selfRemoveImplicit = try container.decodeIfPresent(Bool.self, forKey: .selfRemoveImplicit) ?? false
            e2eeInviteJoinMode = try container.decodeIfPresent(Bool.self, forKey: .e2eeInviteJoinMode) ?? false
            kpHealthV2 = try container.decodeIfPresent(Bool.self, forKey: .kpHealthV2) ?? false
            inlineExternalJoinReceipt = try container.decodeIfPresent(Bool.self, forKey: .inlineExternalJoinReceipt) ?? false
            batchExternalJoin = try container.decodeIfPresent(Bool.self, forKey: .batchExternalJoin) ?? false
        }
    }

    public let apiVersion: Int
    public let features: Features
    /// When `true`, Bellboy's client version update policy is enabled (`B05B`).
    public let clientVersionPolicyEnabled: Bool
    /// Evaluated client version update policy for the requesting platform/version/build,
    /// omitted (`nil`) when policy is disabled or client platform is unknown (`B05B`).
    public let clientVersion: ClientVersionPolicyPayload?

    /// Conservative fallback used on 404, missing fields, decode failure, or network errors.
    public static let fallback = ServerCapabilitiesPayload(
        apiVersion: 1,
        features: Features(
            selfRemoveImplicit: false,
            e2eeInviteJoinMode: false,
            kpHealthV2: false,
            inlineExternalJoinReceipt: false,
            batchExternalJoin: false
        ),
        clientVersionPolicyEnabled: false,
        clientVersion: nil
    )

    public init(
        apiVersion: Int = 1,
        features: Features = Features(),
        clientVersionPolicyEnabled: Bool = false,
        clientVersion: ClientVersionPolicyPayload? = nil
    ) {
        self.apiVersion = apiVersion
        self.features = features
        self.clientVersionPolicyEnabled = clientVersionPolicyEnabled
        self.clientVersion = clientVersion
    }

    enum CodingKeys: String, CodingKey {
        case apiVersion = "api_version"
        case features
        case clientVersionPolicyEnabled = "client_version_policy_enabled"
        case clientVersion = "client_version"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        apiVersion = try container.decodeIfPresent(Int.self, forKey: .apiVersion) ?? 1
        features = try container.decodeIfPresent(Features.self, forKey: .features) ?? Features()
        clientVersionPolicyEnabled = try container.decodeIfPresent(Bool.self, forKey: .clientVersionPolicyEnabled) ?? false
        clientVersion = (try? container.decodeIfPresent(ClientVersionPolicyPayload.self, forKey: .clientVersion)) ?? nil
    }
}

/// Thread-safe session cache with single-flight coalescing for `GET /v1/capabilities`.
///
/// - Caches successful `200` responses and permanent unsupported status codes (`404`/`405`/`501`)
///   until `clear()` is called on disconnect/logout.
/// - Transient network/5xx/decode failures return `.fallback` without poisoning the cache so a
///   subsequent healthy call can still discover server capabilities.
final class ServerCapabilitiesCache {
    private let lock = NSLock()
    private var cached: ServerCapabilitiesPayload?
    private var inFlight = false
    private var waiters: [(ServerCapabilitiesPayload) -> Void] = []
    private var generation: UInt64 = 0

    var cachedValue: ServerCapabilitiesPayload? {
        lock.lock()
        defer { lock.unlock() }
        return cached
    }

    func get(
        forceRefresh: Bool = false,
        fetch: (@escaping (Result<ServerCapabilitiesPayload, Error>) -> Void) -> Void,
        completion: @escaping (ServerCapabilitiesPayload) -> Void
    ) {
        lock.lock()
        if !forceRefresh, let cached {
            lock.unlock()
            completion(cached)
            return
        }
        waiters.append(completion)
        if inFlight {
            lock.unlock()
            return
        }
        inFlight = true
        let requestGeneration = generation
        lock.unlock()

        fetch { [weak self] result in
            guard let self else {
                completion(.fallback)
                return
            }
            let resolved: ServerCapabilitiesPayload
            let shouldCache: Bool
            switch result {
            case .success(let payload):
                resolved = payload
                shouldCache = true
            case .failure(let error):
                resolved = .fallback
                shouldCache = Self.isPermanentUnsupportedEndpointError(error)
            }

            self.lock.lock()
            guard self.generation == requestGeneration else {
                self.lock.unlock()
                return
            }
            if shouldCache {
                self.cached = resolved
            }
            self.inFlight = false
            let pending = self.waiters
            self.waiters.removeAll()
            self.lock.unlock()

            for callback in pending {
                callback(resolved)
            }
        }
    }

    func clear() {
        lock.lock()
        generation &+= 1
        cached = nil
        inFlight = false
        let pending = waiters
        waiters.removeAll()
        lock.unlock()

        for callback in pending {
            callback(.fallback)
        }
    }

    private static func isPermanentUnsupportedEndpointError(_ error: Error) -> Bool {
        let apiError = (error as? ErmisApiError)
            ?? ((error as? ClientError)?.underlyingError as? ErmisApiError)
        guard let statusCode = apiError?.httpStatusCode else { return false }
        return statusCode == 404 || statusCode == 405 || statusCode == 501
    }
}
