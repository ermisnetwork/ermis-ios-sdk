//
// Copyright 2026 Ermis Inc.
//

import Combine
import Foundation
import XCTest
@testable import ErmisChat

/// Comprehensive verification suite for Branch B05B (`feat/client_version_update_policy`, `#22`):
/// - Strict separation of `sdkVersion` (`X-Ermis-Sdk-Version`) from host app version (`X-Ermis-Client-Version`)
///   and positive numeric build (`X-Ermis-Client-Build`), with `ErmisClientConfig` overrides.
/// - Consistent header injection across `DefaultRequestEncoder` / `ErmisClientFactory`.
/// - Additive & legacy-tolerant `ServerCapabilitiesPayload` decoding (`client_version_policy_enabled`, `client_version`).
/// - HTTP `426 Upgrade Required` (`reason == "client_upgrade_required"`) interception in `APIClient` (no retries).
/// - Unified `ClientUpdatePolicy` mapping (`none` / `soft_update` / `force_update` / rollback) exposed on
///   `ErmisClient` via `currentClientUpdatePolicy`, Combine `clientUpdatePolicyPublisher`,
///   `onClientUpdatePolicyChanged`, and cancellable observers.
final class B05BClientVersionPolicyTests: XCTestCase {

    // MARK: - Test URLProtocol

    private final class B05BStubURLProtocol: URLProtocol {
        static let lock = NSLock()
        static var handler: ((URLRequest) throws -> (Int, [String: String], Data))?
        static var capturedRequests: [URLRequest] = []

        static func reset() {
            lock.lock()
            handler = nil
            capturedRequests = []
            lock.unlock()
        }

        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == "b05b-policy.invalid"
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            Self.lock.lock()
            Self.capturedRequests.append(request)
            let currentHandler = Self.handler
            Self.lock.unlock()

            do {
                let (status, headers, body) = try currentHandler?(request) ?? (500, [:], Data())
                let response = try XCTUnwrap(
                    HTTPURLResponse(
                        url: XCTUnwrap(request.url),
                        statusCode: status,
                        httpVersion: nil,
                        headerFields: headers
                    )
                )
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    override func tearDown() {
        B05BStubURLProtocol.reset()
        super.tearDown()
    }

    private func makeTestAPIClient(
        metadata: ErmisClientVersionMetadata
    ) throws -> APIClient {
        let base = try XCTUnwrap(URL(string: "https://b05b-policy.invalid"))
        let encoder = DefaultRequestEncoder(
            baseURL: base,
            authURL: base,
            stickerURL: base,
            apiKey: APIKey("b05b-fixture-key")
        )
        encoder.clientVersionMetadata = metadata
        let decoder = DefaultRequestDecoder()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [B05BStubURLProtocol.self]
        return APIClient(
            sessionConfiguration: config,
            requestEncoder: encoder,
            requestDecoder: decoder,
            uploader: ErmisUploader(
                uploadClient: ErmisUploadClient(
                    encoder: encoder,
                    decoder: decoder,
                    sessionConfiguration: config
                )
            ),
            downloader: ErmisDownloader(
                client: ErmisDownloadClient(sessionConfiguration: config)
            )
        )
    }

    private func makeTestErmisClient(
        clientVersion: String? = "1.7.10",
        clientBuild: UInt64? = 357,
        sdkVersion: String = "1.2.3"
    ) throws -> ErmisClient {
        let env = try XCTUnwrap(
            EndpointEnviroment(
                baseURLString: "https://b05b-policy.invalid",
                authURLString: "https://b05b-policy.invalid",
                stickerURLString: "https://b05b-policy.invalid"
            )
        )
        var config = ErmisClientConfig(
            apiKeyString: "b05b-fixture-key",
            endpointEnviroment: env,
            isErmis: false
        )
        config.isLocalStorageEnabled = false
        config.localStorageScope = .inMemory
        config.shouldInitializeMls = false
        config.isClientInActiveMode = false
        config.clientVersion = clientVersion
        config.clientBuild = clientBuild
        config.sdkVersion = sdkVersion
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [B05BStubURLProtocol.self]
        config.urlSessionConfiguration = sessionConfig
        return ErmisClient(config: config, token: nil, notificationTokenProvider: nil)
    }

    // MARK: - 1. Version Separation & Header Injection

    func testVersionMetadataSeparatesSdkVersionFromHostAppVersionAndBuild() {
        // 1. Standard host bundle values stay separate from SDK version.
        let fromBundle = ErmisClientVersionMetadata.resolve(
            explicitClientVersion: nil,
            explicitClientBuild: nil,
            explicitSdkVersion: "1.4.2",
            infoDictionary: [
                "CFBundleShortVersionString": "2.3.1",
                "CFBundleVersion": "20260822163908",
            ]
        )
        XCTAssertEqual(fromBundle.platform, "ios")
        XCTAssertEqual(fromBundle.clientVersion, "2.3.1")
        XCTAssertEqual(fromBundle.clientBuild, 20260822163908)
        XCTAssertEqual(fromBundle.sdkVersion, "1.4.2")

        // 2. Missing host values NEVER fall back to sdkVersion.
        let missingHost = ErmisClientVersionMetadata.resolve(
            explicitClientVersion: nil,
            explicitClientBuild: nil,
            explicitSdkVersion: "1.4.2",
            infoDictionary: [:]
        )
        XCTAssertEqual(missingHost.platform, "ios")
        XCTAssertNil(missingHost.clientVersion, "Host version must never substitute sdkVersion")
        XCTAssertNil(missingHost.clientBuild, "Host build must never substitute sdkVersion")
        XCTAssertEqual(missingHost.sdkVersion, "1.4.2")

        // 3. Invalid/non-positive CFBundleVersion values are rejected safely (fail-open).
        let invalidBuilds: [Any] = [
            "0",
            "-10",
            "1.0.0",
            "$(CURRENT_PROJECT_VERSION)",
            "123abc",
            "999999999999999999999", // > 20 bytes / overflows UInt64
            NSNumber(value: true),
            NSNumber(value: 0),
            NSNumber(value: 12.5),
        ]
        for rawBuild in invalidBuilds {
            let resolved = ErmisClientVersionMetadata.resolve(
                explicitClientVersion: nil,
                explicitClientBuild: nil,
                explicitSdkVersion: "1.0.0",
                infoDictionary: [
                    "CFBundleShortVersionString": "1.8.0",
                    "CFBundleVersion": rawBuild,
                ]
            )
            XCTAssertNil(resolved.clientBuild, "Invalid CFBundleVersion \(rawBuild) must be omitted")
        }

        // 4. Explicit config overrides win over bundle info, and explicit build=0 omits build header.
        let overridden = ErmisClientVersionMetadata.resolve(
            explicitClientVersion: "3.0.0-beta.1",
            explicitClientBuild: 0,
            explicitSdkVersion: "1.9.0",
            infoDictionary: [
                "CFBundleShortVersionString": "1.0.0",
                "CFBundleVersion": "999",
            ]
        )
        XCTAssertEqual(overridden.clientVersion, "3.0.0-beta.1")
        XCTAssertNil(overridden.clientBuild, "Explicit build 0 must not fall back to Bundle.main or send 0")
        XCTAssertEqual(overridden.sdkVersion, "1.9.0")

        // 5. Rejects CRLF/whitespace/oversized version tokens.
        let injected = ErmisClientVersionMetadata.resolve(
            explicitClientVersion: "1.0.0\r\nX-Injected: evil",
            explicitClientBuild: 42,
            explicitSdkVersion: String(repeating: "a", count: 33),
            infoDictionary: [:]
        )
        XCTAssertNil(injected.clientVersion)
        XCTAssertEqual(injected.clientBuild, 42)
        XCTAssertNil(injected.sdkVersion)
    }

    func testRequestEncoderAttachesVersionHeadersConsistentlyAndPreservesSeparation() throws {
        let base = try XCTUnwrap(URL(string: "https://b05b-policy.invalid"))
        let encoder = DefaultRequestEncoder(
            baseURL: base,
            authURL: base,
            stickerURL: base,
            apiKey: APIKey("fixture")
        )
        encoder.clientVersionMetadata = ErmisClientVersionMetadata(
            platform: "ios",
            clientVersion: "1.7.10",
            clientBuild: 357,
            sdkVersion: "1.0.0"
        )

        // Normal endpoint (`GET /v1/capabilities`)
        let capRequest = try encoder.encodeRequest(for: Endpoint<ServerCapabilitiesPayload>.serverCapabilities())
        XCTAssertEqual(capRequest.value(forHTTPHeaderField: "X-Ermis-Client-Platform"), "ios")
        XCTAssertEqual(capRequest.value(forHTTPHeaderField: "X-Ermis-Client-Version"), "1.7.10")
        XCTAssertEqual(capRequest.value(forHTTPHeaderField: "X-Ermis-Client-Build"), "357")
        XCTAssertEqual(capRequest.value(forHTTPHeaderField: "X-Ermis-Sdk-Version"), "1.0.0")
        XCTAssertEqual(capRequest.cachePolicy, .reloadIgnoringLocalCacheData)

        // Auth endpoint (`POST /uss/v1/auth/...`)
        let authRequest = try encoder.encodeRequest(
            for: Endpoint<AuthenticationPayload>.loginFirebasePhone(token: "tok", apiKey: "fixture")
        )
        XCTAssertEqual(authRequest.value(forHTTPHeaderField: "X-Ermis-Client-Platform"), "ios")
        XCTAssertEqual(authRequest.value(forHTTPHeaderField: "X-Ermis-Client-Version"), "1.7.10")
        XCTAssertEqual(authRequest.value(forHTTPHeaderField: "X-Ermis-Client-Build"), "357")
        XCTAssertEqual(authRequest.value(forHTTPHeaderField: "X-Ermis-Sdk-Version"), "1.0.0")

        // When host app version/build are nil, only platform + sdk version headers are sent.
        encoder.clientVersionMetadata = ErmisClientVersionMetadata(
            platform: "ios",
            clientVersion: nil,
            clientBuild: nil,
            sdkVersion: "1.0.0"
        )
        let minimalRequest = try encoder.encodeRequest(for: Endpoint<ServerCapabilitiesPayload>.serverCapabilities())
        XCTAssertEqual(minimalRequest.value(forHTTPHeaderField: "X-Ermis-Client-Platform"), "ios")
        XCTAssertNil(minimalRequest.value(forHTTPHeaderField: "X-Ermis-Client-Version"))
        XCTAssertNil(minimalRequest.value(forHTTPHeaderField: "X-Ermis-Client-Build"))
        XCTAssertEqual(minimalRequest.value(forHTTPHeaderField: "X-Ermis-Sdk-Version"), "1.0.0")
    }

    func testErmisClientFactoryPropagatesConfigVersionOverridesToEncoders() throws {
        let env = try XCTUnwrap(
            EndpointEnviroment(
                baseURLString: "https://b05b-policy.invalid",
                authURLString: "https://b05b-policy.invalid",
                stickerURLString: "https://b05b-policy.invalid"
            )
        )
        var config = ErmisClientConfig(
            apiKeyString: "fixture",
            endpointEnviroment: env,
            isErmis: false
        )
        config.clientVersion = "2.5.0"
        config.clientBuild = 910
        config.sdkVersion = "1.3.0"

        let factory = ErmisClientFactory(config: config, environment: .init())
        let apiEncoder = try XCTUnwrap(factory.makeApiClientRequestEncoder() as? DefaultRequestEncoder)
        let wsEncoder = try XCTUnwrap(factory.makeWebSocketRequestEncoder() as? DefaultRequestEncoder)

        XCTAssertEqual(apiEncoder.clientVersionMetadata.clientVersion, "2.5.0")
        XCTAssertEqual(apiEncoder.clientVersionMetadata.clientBuild, 910)
        XCTAssertEqual(apiEncoder.clientVersionMetadata.sdkVersion, "1.3.0")
        XCTAssertEqual(wsEncoder.clientVersionMetadata, apiEncoder.clientVersionMetadata)
    }

    // MARK: - 2. ServerCapabilitiesPayload Additive Decoding

    func testServerCapabilitiesDecodesEnabledDisabledLegacyAndMalformedClientVersion() throws {
        // 1. Enabled with full `client_version` payload.
        let enabledJSON = #"""
        {
          "api_version": 1,
          "supported_api_versions": [1],
          "auth_mode": "sdk",
          "features": {
            "self_remove_implicit": true,
            "e2ee_invite_join_mode": true,
            "kp_health_v2": true
          },
          "client_version_policy_enabled": true,
          "client_version": {
            "platform": "ios",
            "received_version": "1.7.10",
            "received_build": 357,
            "min_version": "1.8.0",
            "min_build": 360,
            "latest_version": "1.8.2",
            "latest_build": 365,
            "update_action": "force_update",
            "reload_strategy": null,
            "store_url": "https://apps.apple.com/app/id123456789",
            "release_notes_url": "https://docs.ermis.network/changelog",
            "message": "Please update to continue.",
            "check_interval_seconds": 600
          }
        }
        """#
        let enabled = try JSONDecoder().decode(ServerCapabilitiesPayload.self, from: Data(enabledJSON.utf8))
        XCTAssertTrue(enabled.clientVersionPolicyEnabled)
        XCTAssertTrue(enabled.features.kpHealthV2)
        let cv = try XCTUnwrap(enabled.clientVersion)
        XCTAssertEqual(cv.platform, "ios")
        XCTAssertEqual(cv.receivedVersion, "1.7.10")
        XCTAssertEqual(cv.receivedBuild, 357)
        XCTAssertEqual(cv.minVersion, "1.8.0")
        XCTAssertEqual(cv.minBuild, 360)
        XCTAssertEqual(cv.latestVersion, "1.8.2")
        XCTAssertEqual(cv.latestBuild, 365)
        XCTAssertEqual(cv.updateAction, .forceUpdate)
        XCTAssertNil(cv.reloadStrategy)
        XCTAssertEqual(cv.storeURL, "https://apps.apple.com/app/id123456789")
        XCTAssertEqual(cv.releaseNotesURL, "https://docs.ermis.network/changelog")
        XCTAssertEqual(cv.message, "Please update to continue.")
        XCTAssertEqual(cv.checkIntervalSeconds, 600)

        let mapped = ClientUpdatePolicy(capabilities: cv)
        XCTAssertEqual(mapped.source, .capabilities)
        XCTAssertTrue(mapped.requiresForceUpdate)
        XCTAssertFalse(mapped.suggestsSoftUpdate)
        XCTAssertEqual(mapped.storeURL?.absoluteString, "https://apps.apple.com/app/id123456789")
        XCTAssertEqual(mapped.releaseNotesURL?.absoluteString, "https://docs.ermis.network/changelog")

        // 2. Disabled policy (`client_version` omitted).
        let disabledJSON = #"""
        {
          "api_version": 1,
          "features": { "kp_health_v2": true },
          "client_version_policy_enabled": false
        }
        """#
        let disabled = try JSONDecoder().decode(ServerCapabilitiesPayload.self, from: Data(disabledJSON.utf8))
        XCTAssertFalse(disabled.clientVersionPolicyEnabled)
        XCTAssertNil(disabled.clientVersion)
        XCTAssertTrue(disabled.features.kpHealthV2)

        // 3. Legacy server omitting both new fields.
        let legacyJSON = #"{"api_version":1,"features":{"self_remove_implicit":true}}"#
        let legacy = try JSONDecoder().decode(ServerCapabilitiesPayload.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(legacy.clientVersionPolicyEnabled)
        XCTAssertNil(legacy.clientVersion)
        XCTAssertTrue(legacy.features.selfRemoveImplicit)

        // 4. Malformed `client_version` field does not break existing capability flags.
        let malformedJSON = #"""
        {
          "api_version": 1,
          "features": { "kp_health_v2": true },
          "client_version_policy_enabled": true,
          "client_version": "unexpected-string"
        }
        """#
        let malformed = try JSONDecoder().decode(ServerCapabilitiesPayload.self, from: Data(malformedJSON.utf8))
        XCTAssertTrue(malformed.clientVersionPolicyEnabled)
        XCTAssertNil(malformed.clientVersion)
        XCTAssertTrue(malformed.features.kpHealthV2)

        // 5. Unknown future `update_action` decodes without throwing.
        let futureActionJSON = #"""
        {
          "platform": "ios",
          "update_action": "gradual_prompt",
          "check_interval_seconds": 0
        }
        """#
        let future = try JSONDecoder().decode(ClientVersionPolicyPayload.self, from: Data(futureActionJSON.utf8))
        XCTAssertEqual(future.updateAction, .unknown("gradual_prompt"))
        XCTAssertEqual(future.checkIntervalSeconds, 900)
    }

    func testClientUpdatePolicySanitizesUnsafeAndMissingURLs() {
        let unsafePolicy = ClientUpdatePolicy(
            source: .http426,
            platform: "ios",
            action: .forceUpdate,
            storeURL: "javascript:alert(1)",
            releaseNotesURL: "file:///etc/passwd",
            message: "  Update required  "
        )
        XCTAssertNil(unsafePolicy.storeURL, "Unsafe store_url scheme must be rejected")
        XCTAssertNil(unsafePolicy.releaseNotesURL, "Unsafe release_notes_url scheme must be rejected")
        XCTAssertEqual(unsafePolicy.message, "Update required")

        let itmsPolicy = ClientUpdatePolicy(
            source: .capabilities,
            platform: "ios",
            action: .softUpdate,
            storeURL: "itms-apps://itunes.apple.com/app/id123456789"
        )
        XCTAssertEqual(itmsPolicy.storeURL?.scheme, "itms-apps")
        XCTAssertTrue(itmsPolicy.suggestsSoftUpdate)
        XCTAssertFalse(itmsPolicy.requiresForceUpdate)
    }

    // MARK: - 3. HTTP 426 Interception & Publishing

    func testHttp426InterceptsUpgradeRequiredPublishesPolicyAndDoesNotRetry() throws {
        let api = try makeTestAPIClient(
            metadata: ErmisClientVersionMetadata(
                platform: "ios",
                clientVersion: "1.7.0",
                clientBuild: 350,
                sdkVersion: "1.0.0"
            )
        )
        defer { api.session.invalidateAndCancel() }

        let body426 = #"""
        {
          "code": 426,
          "reason": "client_upgrade_required",
          "platform": "ios",
          "min_version": "1.8.0",
          "min_build": 360,
          "update_action": "force_update",
          "reload_strategy": null,
          "store_url": "https://apps.apple.com/app/id999999999",
          "release_notes_url": "https://docs.ermis.network/changelog",
          "message": "Please update the application to the latest version to continue."
        }
        """#
        B05BStubURLProtocol.handler = { _ in
            (426, ["Content-Type": "application/json"], Data(body426.utf8))
        }

        var combineValues: [ClientUpdatePolicy?] = []
        let cancellable = api.clientUpdatePolicyPublisher.sink { combineValues.append($0) }
        defer { cancellable.cancel() }

        var callbackValues: [ClientUpdatePolicy?] = []
        api.onClientUpdatePolicyChanged = { callbackValues.append($0) }

        var observerValues: [ClientUpdatePolicy?] = []
        let observerToken = api.addClientUpdatePolicyObserver { observerValues.append($0) }
        defer { observerToken.cancel() }

        let exp = expectation(description: "426 fails without retries")
        var receivedError: Error?
        api.request(
            endpoint: Endpoint<EmptyResponse>(
                path: .capabilities,
                method: .get,
                needToken: false
            )
        ) { result in
            if case .failure(let error) = result {
                receivedError = error
            }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        // Must fail with ClientError.ClientUpgradeRequired and never retry.
        XCTAssertEqual(B05BStubURLProtocol.capturedRequests.count, 1, "426 must never be retried")
        let upgradeError = try XCTUnwrap(receivedError as? ClientError.ClientUpgradeRequired)
        XCTAssertEqual(upgradeError.payload.code, 426)
        XCTAssertEqual(upgradeError.payload.reason, "client_upgrade_required")
        XCTAssertEqual(upgradeError.payload.minVersion, "1.8.0")
        XCTAssertEqual(upgradeError.payload.minBuild, 360)
        XCTAssertEqual((upgradeError.underlyingError as? ErmisApiError)?.httpStatusCode, 426)

        // Verify state & all 3 notification mechanisms.
        let activePolicy = try XCTUnwrap(api.currentClientUpdatePolicy)
        XCTAssertEqual(activePolicy.source, .http426)
        XCTAssertEqual(activePolicy.action, .forceUpdate)
        XCTAssertTrue(activePolicy.requiresForceUpdate)
        XCTAssertEqual(activePolicy.minVersion, "1.8.0")
        XCTAssertEqual(activePolicy.minBuild, 360)
        XCTAssertEqual(activePolicy.storeURL?.absoluteString, "https://apps.apple.com/app/id999999999")
        XCTAssertEqual(activePolicy.message, "Please update the application to the latest version to continue.")

        XCTAssertEqual(combineValues, [nil, activePolicy])
        XCTAssertEqual(callbackValues, [activePolicy])
        XCTAssertEqual(observerValues, [activePolicy])
    }

    func testHttp426WithDifferentReasonDoesNotPublishUpdatePolicy() throws {
        let api = try makeTestAPIClient(metadata: ErmisClientVersionMetadata(sdkVersion: "1.0.0"))
        defer { api.session.invalidateAndCancel() }

        B05BStubURLProtocol.handler = { _ in
            (426, [:], Data(#"{"code":426,"reason":"proxy_tls_upgrade","message":"Upgrade TLS"}"#.utf8))
        }

        var callbackCount = 0
        api.onClientUpdatePolicyChanged = { _ in callbackCount += 1 }

        let exp = expectation(description: "non-matching 426 fails")
        var receivedError: Error?
        api.request(
            endpoint: Endpoint<EmptyResponse>(path: .capabilities, method: .get, needToken: false)
        ) { result in
            if case .failure(let error) = result { receivedError = error }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        XCTAssertFalse(receivedError is ClientError.ClientUpgradeRequired)
        XCTAssertNil(api.currentClientUpdatePolicy)
        XCTAssertEqual(callbackCount, 0)
    }

    // MARK: - 4. End-to-End ErmisClient Policy Transitions (none -> soft -> force -> rollback)

    func testErmisClientCapabilitiesTransitionsAndObserverCancellation() throws {
        let client = try makeTestErmisClient(
            clientVersion: "1.8.0",
            clientBuild: 360,
            sdkVersion: "1.5.0"
        )

        var publishedActions: [ClientUpdateAction?] = []
        let sub = client.clientUpdatePolicyPublisher.sink { publishedActions.append($0?.action) }
        defer { sub.cancel() }

        var callbackActions: [ClientUpdateAction?] = []
        client.onClientUpdatePolicyChanged = { callbackActions.append($0?.action) }

        var cancelableObserverActions: [ClientUpdateAction?] = []
        let token = client.addClientUpdatePolicyObserver { cancelableObserverActions.append($0?.action) }

        let responses: [String] = [
            // 1. none
            #"""
            {
              "api_version": 1,
              "features": {},
              "client_version_policy_enabled": true,
              "client_version": {
                "platform": "ios",
                "received_version": "1.8.0",
                "received_build": 360,
                "latest_version": "1.8.0",
                "latest_build": 360,
                "update_action": "none",
                "check_interval_seconds": 900
              }
            }
            """#,
            // 2. soft_update
            #"""
            {
              "api_version": 1,
              "features": {},
              "client_version_policy_enabled": true,
              "client_version": {
                "platform": "ios",
                "received_version": "1.8.0",
                "received_build": 360,
                "min_version": "1.7.0",
                "min_build": 350,
                "latest_version": "1.8.2",
                "latest_build": 365,
                "update_action": "soft_update",
                "store_url": "https://apps.apple.com/app/id123456789",
                "message": "New version 1.8.2 is available.",
                "check_interval_seconds": 900
              }
            }
            """#,
            // 3. force_update
            #"""
            {
              "api_version": 1,
              "features": {},
              "client_version_policy_enabled": true,
              "client_version": {
                "platform": "ios",
                "received_version": "1.8.0",
                "received_build": 360,
                "min_version": "1.9.0",
                "min_build": 370,
                "latest_version": "1.9.0",
                "latest_build": 370,
                "update_action": "force_update",
                "store_url": null,
                "message": "Security update required.",
                "check_interval_seconds": 300
              }
            }
            """#,
            // 4. rollback (policy disabled)
            #"""
            {
              "api_version": 1,
              "features": {},
              "client_version_policy_enabled": false
            }
            """#,
        ]

        var index = 0
        B05BStubURLProtocol.handler = { _ in
            let body = responses[min(index, responses.count - 1)]
            index += 1
            return (200, ["Cache-Control": "no-store"], Data(body.utf8))
        }

        func fetchStep(_ label: String) {
            let exp = expectation(description: label)
            client.fetchServerCapabilities(forceRefresh: true) { _ in
                exp.fulfill()
            }
            wait(for: [exp], timeout: 5)
        }

        fetchStep("step 1: none")
        XCTAssertEqual(client.currentClientUpdatePolicy?.action, ClientUpdateAction.none)
        XCTAssertEqual(client.currentClientUpdatePolicy?.source, .capabilities)

        // Verify headers sent on actual ErmisClient request.
        let sentRequest = try XCTUnwrap(B05BStubURLProtocol.capturedRequests.first)
        XCTAssertEqual(sentRequest.value(forHTTPHeaderField: "X-Ermis-Client-Platform"), "ios")
        XCTAssertEqual(sentRequest.value(forHTTPHeaderField: "X-Ermis-Client-Version"), "1.8.0")
        XCTAssertEqual(sentRequest.value(forHTTPHeaderField: "X-Ermis-Client-Build"), "360")
        XCTAssertEqual(sentRequest.value(forHTTPHeaderField: "X-Ermis-Sdk-Version"), "1.5.0")

        fetchStep("step 2: soft_update")
        XCTAssertEqual(client.currentClientUpdatePolicy?.action, .softUpdate)
        XCTAssertEqual(client.currentClientUpdatePolicy?.latestBuild, 365)
        XCTAssertEqual(client.currentClientUpdatePolicy?.latestVersion, "1.8.2")
        XCTAssertTrue(client.currentClientUpdatePolicy?.suggestsSoftUpdate == true)

        // Cancel observer token before step 3 to confirm clean unsubscription.
        token.cancel()

        fetchStep("step 3: force_update")
        XCTAssertEqual(client.currentClientUpdatePolicy?.action, .forceUpdate)
        XCTAssertTrue(client.currentClientUpdatePolicy?.requiresForceUpdate == true)
        XCTAssertNil(client.currentClientUpdatePolicy?.storeURL)
        XCTAssertEqual(client.currentClientUpdatePolicy?.checkIntervalSeconds, 300)

        fetchStep("step 4: rollback")
        XCTAssertNil(client.currentClientUpdatePolicy)

        XCTAssertEqual(publishedActions, [nil, ClientUpdateAction.none, .softUpdate, .forceUpdate, nil])
        XCTAssertEqual(callbackActions, [ClientUpdateAction.none, .softUpdate, .forceUpdate, nil])
        XCTAssertEqual(cancelableObserverActions, [ClientUpdateAction.none, .softUpdate])
    }
}
