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

        public init(selfRemoveImplicit: Bool = false) {
            self.selfRemoveImplicit = selfRemoveImplicit
        }

        enum CodingKeys: String, CodingKey {
            case selfRemoveImplicit = "self_remove_implicit"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            selfRemoveImplicit = try container.decodeIfPresent(Bool.self, forKey: .selfRemoveImplicit) ?? false
        }
    }

    public let apiVersion: Int
    public let features: Features

    /// Conservative fallback used on 404, missing fields, decode failure, or network errors.
    public static let fallback = ServerCapabilitiesPayload(
        apiVersion: 1,
        features: Features(selfRemoveImplicit: false)
    )

    public init(apiVersion: Int = 1, features: Features = Features()) {
        self.apiVersion = apiVersion
        self.features = features
    }

    enum CodingKeys: String, CodingKey {
        case apiVersion = "api_version"
        case features
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        apiVersion = try container.decodeIfPresent(Int.self, forKey: .apiVersion) ?? 1
        features = try container.decodeIfPresent(Features.self, forKey: .features) ?? Features()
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
