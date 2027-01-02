import XCTest
import CryptoKit
import open_mls_ios
@testable import ErmisChat

final class MlsRequestProofAuthorizerTests: XCTestCase {
    private func fixtureAuthorization(project: String, user: String = "proof-user") throws -> String {
        let payload = try JSONSerialization.data(withJSONObject: ["user_id": user, "client_id": UUID().uuidString,
            "project_id": project, "chain_id": 1, "ermis": false]).base64EncodedString()
        return "Bearer e30." + payload + ".fixture"
    }

    private final class FixtureProtocol: URLProtocol {
        static var handler: ((URLRequest) throws -> Data)?
        static var statusCode = 200
        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "mls-proof.invalid" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            do {
                let data = try Self.handler?(request) ?? Data()
                let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: Self.statusCode, httpVersion: nil, headerFields: nil))
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
        override func stopLoading() {}
    }

    private final class ExpiringProofEncoder: DefaultRequestEncoder {
        var calls = 0
        override func encodeRequest<ResponsePayload: Decodable>(for endpoint: Endpoint<ResponsePayload>,
            completion: @escaping (Result<URLRequest, Error>) -> Void) {
            calls += 1
            if calls == 1 { completion(.failure(ClientError.ExpiredToken())) }
            else { completion(.success(URLRequest(url: baseURL))) }
        }
    }

    func testEncodingExpiryJoinsRefreshAndRetriesInsteadOfFailingCandidate() throws {
        struct Response: Decodable { let ok: Bool }
        let base = try XCTUnwrap(URL(string: "https://mls-proof.invalid"))
        let encoder = ExpiringProofEncoder(baseURL: base, authURL: base, stickerURL: base, apiKey: APIKey("fixture"))
        let decoder = DefaultRequestDecoder()
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]
        FixtureProtocol.statusCode = 200; FixtureProtocol.handler = { _ in Data(#"{"ok":true}"#.utf8) }
        defer { FixtureProtocol.handler = nil }
        let api = APIClient(sessionConfiguration: config, requestEncoder: encoder, requestDecoder: decoder,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: encoder, decoder: decoder, sessionConfiguration: config)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: config)))
        var refreshes = 0
        api.tokenRefresher = { done in refreshes += 1; done(nil) }
        let done = expectation(description: "encoding401 refresh and retry")
        api.request(endpoint: Endpoint<Response>(path: .mlsControl("v1/e2ee/channels/team/fixture/external_join/operations/fixture"), method: .get)) { result in
            XCTAssertEqual(try? result.get().ok, true)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(refreshes, 1); XCTAssertEqual(encoder.calls, 2)
        withExtendedLifetime(api) {}
    }

    func testRegistrationBare401PropagatesRefreshSignalAndDoesNotCache() throws {
        let provider = Provider(), identity = try Identity(provider: provider, userId: "proof-user")
        let project = "00000000-0000-4000-8000-000000000084", device = "proof-device"
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); FixtureProtocol.handler = nil; FixtureProtocol.statusCode = 200 }
        var calls = 0
        FixtureProtocol.statusCode = 401
        FixtureProtocol.handler = { _ in calls += 1; return Data() }
        let authorizer = MlsRequestProofAuthorizer(session: session) {
            MlsRequestProofOwner(userId: "proof-user", deviceId: device, publicKey: identity.signaturePublicKey(), assertCurrent: {},
                registrationSignature: { try identity.deviceRegistrationSignature(deviceId: $0, projectId: $1, issuedAt: $2) },
                sign: { try identity.lorRequestSignature(contextJson: $0) })
        }
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://mls-proof.invalid/v1/e2ee/channels/team/\(project):scope/external_join")))
        request.httpMethod = "POST"; request.httpBody = Data("exact candidate body".utf8)
        request.setValue(device, forHTTPHeaderField: "X-Device-ID")
        for status in [401, 403, 503] {
            FixtureProtocol.statusCode = status
            let done = expectation(description: "registration status \(status)")
            if request.value(forHTTPHeaderField: "Authorization") == nil {
                request.setValue(try fixtureAuthorization(project: project), forHTTPHeaderField: "Authorization")
            }
            authorizer.authorize(request) { result in
                if case .failure(let error) = result { XCTAssertEqual(error is ClientError.ExpiredToken, status == 401) }
                else { XCTFail("Failed registration must not authorize a join") }
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
        }
        XCTAssertEqual(calls, 3)
    }

    func testFinalTargetBodyDigestNativeSignatureAndCachedReceiptPreflight() throws {
        let provider = Provider(), identity = try Identity(provider: provider, userId: "proof-user")
        let project = "00000000-0000-4000-8000-000000000084"
        let device = "proof-device", registration = UUID().uuidString.lowercased()
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); FixtureProtocol.handler = nil }
        var registrations = 0
        FixtureProtocol.handler = { request in
            registrations += 1
            XCTAssertEqual(request.url?.path, "/v1/e2ee/devices/register")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer e30.") == true)
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }; body.append(contentsOf: buffer.prefix(count))
                }
            }
            let proof = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(proof["device_id"] as? String, device)
            XCTAssertEqual(Data(base64Encoded: try XCTUnwrap(proof["signature"] as? String))?.count, 64)
            return try JSONSerialization.data(withJSONObject: ["registration": ["active": true, "registration_id": registration, "generation": 0, "device_id": device]])
        }
        let authorizer = MlsRequestProofAuthorizer(session: session) {
            MlsRequestProofOwner(userId: "proof-user", deviceId: device, publicKey: identity.signaturePublicKey(), assertCurrent: {},
                registrationSignature: { try identity.deviceRegistrationSignature(deviceId: $0, projectId: $1, issuedAt: $2) },
                sign: { try identity.lorRequestSignature(contextJson: $0) })
        }
        for operation in [4, 5] {
            let suffix = operation == 4 ? "external_join" : "external_join/operations/\(UUID().uuidString.lowercased())"
            var request = URLRequest(url: try XCTUnwrap(URL(string: "https://mls-proof.invalid/v1/e2ee/channels/team/\(project):scope/\(suffix)?user_id=proof-user&opaque=a%2Bb")))
            request.httpMethod = operation == 4 ? "POST" : "GET"
            request.httpBody = operation == 4 ? Data(#"{"commit":"AQ==","group_info":"Ag==","epoch":1}"#.utf8) : nil
            request.setValue(device, forHTTPHeaderField: "X-Device-ID")
            request.setValue(try fixtureAuthorization(project: project), forHTTPHeaderField: "Authorization")
            let done = expectation(description: "signed operation \(operation)")
            let original = request
            if request.value(forHTTPHeaderField: "Authorization") == nil {
                request.setValue(try fixtureAuthorization(project: project), forHTTPHeaderField: "Authorization")
            }
            authorizer.authorize(request) { result in
                defer { done.fulfill() }
                do {
                    let signed = try result.get()
                    var header = try XCTUnwrap(signed.value(forHTTPHeaderField: "X-Ermis-MLS-Proof"))
                    header = header.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                    header += String(repeating: "=", count: (4 - header.count % 4) % 4)
                    let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(Data(base64Encoded: header))) as? [String: Any])
                    let context = try XCTUnwrap(envelope["context"] as? [String: Any])
                    XCTAssertEqual(context["operation"] as? Int, operation)
                    XCTAssertEqual(context["registration_id"] as? String, registration)
                    let url = try XCTUnwrap(URLComponents(url: XCTUnwrap(original.url), resolvingAgainstBaseURL: false))
                    XCTAssertEqual(context["target"] as? String, url.percentEncodedPath + "?" + (url.percentEncodedQuery ?? ""))
                    XCTAssertEqual(context["body_sha256"] as? String, SHA256.hash(data: original.httpBody ?? Data()).map { String(format: "%02x", $0) }.joined())
                    XCTAssertEqual(Data(base64Encoded: try XCTUnwrap(envelope["signature"] as? String))?.count, 64)
                    XCTAssertEqual(signed.httpBody, original.httpBody)
                } catch { XCTFail("Proof authorization failed: \(error)") }
            }
            wait(for: [done], timeout: 5)
        }
        XCTAssertEqual(registrations, 1)
    }
    func testOwnershipAndUploadUseProductionProofWithStableBatchId() throws {
        let provider = Provider(), identity = try Identity(provider: provider, userId: "proof-user")
        let project = "00000000-0000-4000-8000-000000000084", device = "proof-device", registration = UUID().uuidString.lowercased()
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); FixtureProtocol.handler = nil }
        FixtureProtocol.statusCode = 200
        FixtureProtocol.handler = { _ in try JSONSerialization.data(withJSONObject: ["registration":["active":true,"device_id":device,"registration_id":registration,"generation":0]]) }
        let authorizer = MlsRequestProofAuthorizer(session: session) {
            MlsRequestProofOwner(userId: "proof-user", deviceId: device, publicKey: identity.signaturePublicKey(), assertCurrent: {},
                registrationSignature: { try identity.deviceRegistrationSignature(deviceId: $0, projectId: $1, issuedAt: $2) }, sign: { try identity.lorRequestSignature(contextJson: $0) })
        }
        // Parser-only fixture JWT, never accepted by a backend or installed into an app.
        let payload = try JSONSerialization.data(withJSONObject: ["user_id":"proof-user","client_id":UUID().uuidString,"project_id":project,"chain_id":1,"ermis":false]).base64EncodedString()
        let token = "e30." + payload + ".fixture"
        let batch = UUID().uuidString.lowercased()
        for operation in [1,2,6,6] {
            let route = operation == 1 ? "ownership/inventory" : operation == 2 ? "ownership/reconcile" : ""
            var request = URLRequest(url: try XCTUnwrap(URL(string: "https://mls-proof.invalid/v1/e2ee/key_packages" + (route.isEmpty ? "" : "/" + route))))
            request.httpMethod = operation == 1 ? "GET" : "POST"
            request.httpBody = operation == 1 ? nil : Data("exact-public-body".utf8)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization"); request.setValue(device, forHTTPHeaderField: "X-Device-ID")
            if operation == 6 { request.setValue(batch, forHTTPHeaderField: "X-Ermis-MLS-Upload-Operation") }
            let done = expectation(description: "operation \(operation)")
            if request.value(forHTTPHeaderField: "Authorization") == nil {
                request.setValue(try fixtureAuthorization(project: project), forHTTPHeaderField: "Authorization")
            }
            authorizer.authorize(request) { result in
                defer { done.fulfill() }
                do {
                    let signed = try result.get(), encoded = try XCTUnwrap(signed.value(forHTTPHeaderField: "X-Ermis-MLS-Proof"))
                    var base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                    base64 += String(repeating: "=", count: (4-base64.count%4)%4)
                    let envelope = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(Data(base64Encoded: base64))) as? [String:Any])
                    let context = try XCTUnwrap(envelope["context"] as? [String:Any])
                    XCTAssertEqual(context["operation"] as? Int, operation)
                    if operation == 6 { XCTAssertEqual(context["request_id"] as? String, batch) }
                    XCTAssertNil(signed.value(forHTTPHeaderField: "X-Ermis-MLS-Upload-Operation"))
                } catch { XCTFail("Proof failed: \(error)") }
            }
            wait(for:[done],timeout:5)
        }
    }

    func testRegistrationDenialsPreserveDeviceBindingAndNeverSendOriginalRequest() throws {
        let provider = Provider(), identity = try Identity(provider: provider, userId: "proof-user")
        let identityBefore = try identity.toBytes()
        let project = "00000000-0000-4000-8000-000000000084", device = "proof-device"
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); FixtureProtocol.handler = nil; FixtureProtocol.statusCode = 200 }
        for reason in ["mls_device_signer_mismatch", "mls_legacy_pool_signer_mismatch", "mls_device_inactive", "mls_device_project_conflict", "mls_device_unauthorized", "mls_signer_owned_by_other_device", "mls_legacy_pool_unverified", "unknown"] {
            var requests = 0
            FixtureProtocol.statusCode = 403
            FixtureProtocol.handler = { request in
                requests += 1
                XCTAssertEqual(request.url?.path, "/v1/e2ee/devices/register")
                return try JSONSerialization.data(withJSONObject: ["reason": reason])
            }
            let authorizer = MlsRequestProofAuthorizer(session: session) {
                MlsRequestProofOwner(userId: "proof-user", deviceId: device, publicKey: identity.signaturePublicKey(), assertCurrent: {},
                    registrationSignature: { try identity.deviceRegistrationSignature(deviceId: $0, projectId: $1, issuedAt: $2) },
                    sign: { try identity.lorRequestSignature(contextJson: $0) })
            }
            var request = URLRequest(url: try XCTUnwrap(URL(string: "https://mls-proof.invalid/v1/e2ee/channels/team/\(project):scope/external_join")))
            request.httpMethod = "POST"; request.setValue(device, forHTTPHeaderField: "X-Device-ID")
            let done = expectation(description: reason)
            if request.value(forHTTPHeaderField: "Authorization") == nil {
                request.setValue(try fixtureAuthorization(project: project), forHTTPHeaderField: "Authorization")
            }
            authorizer.authorize(request) { result in
                if case .failure(let error) = result {
                    XCTAssertEqual((error as? MlsRegistrationFailure)?.reason,
                                   MlsRegistrationFailure.allowedReasons.contains(reason) ? reason : "mls_device_unauthorized")
                }
                else { XCTFail("Rejected registration cannot send join") }
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
            XCTAssertEqual(requests, 1)
            XCTAssertEqual(try identity.toBytes(), identityBefore)
        }
    }

    func testExternalJoinCannotRegisterForDifferentJWTAccountOrProject() throws {
        let provider = Provider(), identity = try Identity(provider: provider, userId: "proof-user")
        let project = "00000000-0000-4000-8000-000000000084", device = "proof-device"
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); FixtureProtocol.handler = nil }
        var requests = 0
        FixtureProtocol.handler = { _ in requests += 1; return Data() }
        let authorizer = MlsRequestProofAuthorizer(session: session) {
            MlsRequestProofOwner(userId: "proof-user", deviceId: device, publicKey: identity.signaturePublicKey(), assertCurrent: {},
                registrationSignature: { try identity.deviceRegistrationSignature(deviceId: $0, projectId: $1, issuedAt: $2) },
                sign: { try identity.lorRequestSignature(contextJson: $0) })
        }
        for (user, jwtProject, reason) in [("another-user", project, "mls_request_account_mismatch"),
            ("proof-user", "00000000-0000-4000-8000-000000000085", "mls_request_project_mismatch")] {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "https://mls-proof.invalid/v1/e2ee/channels/team/\(project):scope/external_join")))
            request.httpMethod = "POST"; request.setValue(device, forHTTPHeaderField: "X-Device-ID")
            request.setValue(try fixtureAuthorization(project: jwtProject, user: user), forHTTPHeaderField: "Authorization")
            let done = expectation(description: reason)
            authorizer.authorize(request) { result in
                if case .failure(let error) = result { XCTAssertEqual((error as? MlsRegistrationFailure)?.reason, reason) }
                else { XCTFail("Foreign request cannot be registered") }
                done.fulfill()
            }
            wait(for: [done], timeout: 1)
        }
        XCTAssertEqual(requests, 0)
    }

    // MARK: - DEC084 B08 Batch External Join Proof Signing & 8 MiB Body Cap Tests

    func testBatchExternalJoinAndReceiptsRoutesSignWithOperation4JwtProjectIdAndExactTarget() throws {
        let provider = Provider(), identity = try Identity(provider: provider, userId: "proof-user")
        let project = "00000000-0000-4000-8000-000000000084"
        let device = "proof-device", registration = UUID().uuidString.lowercased()
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); FixtureProtocol.handler = nil; FixtureProtocol.statusCode = 200 }

        var registrationCount = 0
        FixtureProtocol.statusCode = 200
        FixtureProtocol.handler = { _ in
            registrationCount += 1
            return try JSONSerialization.data(withJSONObject: [
                "registration": [
                    "active": true,
                    "registration_id": registration,
                    "generation": 0,
                    "device_id": device
                ]
            ])
        }

        let authorizer = MlsRequestProofAuthorizer(session: session) {
            MlsRequestProofOwner(
                userId: "proof-user",
                deviceId: device,
                publicKey: identity.signaturePublicKey(),
                assertCurrent: {},
                registrationSignature: { try identity.deviceRegistrationSignature(deviceId: $0, projectId: $1, issuedAt: $2) },
                sign: { try identity.lorRequestSignature(contextJson: $0) }
            )
        }

        let authHeader = try fixtureAuthorization(project: project)
        let batchPaths = [
            "/v1/e2ee/channels/batch_external_join",
            "/v1/e2ee/channels/external_join/receipts/batch"
        ]

        for routePath in batchPaths {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "https://mls-proof.invalid\(routePath)")))
            request.httpMethod = "POST"
            let body = Data(#"{"items":[{"cid":"team:\#(project):ch1"}]}"#.utf8)
            request.httpBody = body
            request.setValue(device, forHTTPHeaderField: "X-Device-ID")
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")

            let done = expectation(description: "batch proof \(routePath)")
            authorizer.authorize(request) { result in
                defer { done.fulfill() }
                do {
                    let signed = try result.get()
                    var encoded = try XCTUnwrap(signed.value(forHTTPHeaderField: "X-Ermis-MLS-Proof"))
                    encoded = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                    encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
                    let envelope = try XCTUnwrap(
                        JSONSerialization.jsonObject(with: XCTUnwrap(Data(base64Encoded: encoded))) as? [String: Any]
                    )
                    let context = try XCTUnwrap(envelope["context"] as? [String: Any])
                    XCTAssertEqual(context["operation"] as? Int, 4, "B08 batch route must map to Operation::ExternalJoin (4)")
                    XCTAssertEqual(context["project_id"] as? String, project.lowercased(), "project_id must come from JWT")
                    XCTAssertEqual(context["target"] as? String, routePath, "target must match exact batch path")
                    XCTAssertEqual(
                        context["body_sha256"] as? String,
                        SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
                    )
                    XCTAssertEqual(Data(base64Encoded: try XCTUnwrap(envelope["signature"] as? String))?.count, 64)
                    XCTAssertEqual(signed.httpBody, body)
                } catch {
                    XCTFail("Expected batch proof authorization to succeed for \(routePath): \(error)")
                }
            }
            wait(for: [done], timeout: 5)
        }
        XCTAssertEqual(registrationCount, 1, "Both batch routes must share cached registration for the same JWT project_id")

        // Verify POST /v1/e2ee/channels/group_info/batch does NOT attach X-Ermis-MLS-Proof.
        var giRequest = URLRequest(url: try XCTUnwrap(URL(string: "https://mls-proof.invalid/v1/e2ee/channels/group_info/batch")))
        giRequest.httpMethod = "POST"
        giRequest.httpBody = Data(#"{"channels":[]}"#.utf8)
        giRequest.setValue(device, forHTTPHeaderField: "X-Device-ID")
        giRequest.setValue(authHeader, forHTTPHeaderField: "Authorization")
        let giDone = expectation(description: "group_info batch unsigned")
        authorizer.authorize(giRequest) { result in
            defer { giDone.fulfill() }
            do {
                let passthrough = try result.get()
                XCTAssertNil(passthrough.value(forHTTPHeaderField: "X-Ermis-MLS-Proof"))
            } catch {
                XCTFail("group_info/batch should pass through unsigned: \(error)")
            }
        }
        wait(for: [giDone], timeout: 5)
    }

    func testBatchExternalJoinAccepts4MiBAnd8MiBButRejectsOver8MiBWhileNonBatchPreserves3MiBCap() throws {
        let provider = Provider(), identity = try Identity(provider: provider, userId: "proof-user")
        let project = "00000000-0000-4000-8000-000000000084"
        let device = "proof-device", registration = UUID().uuidString.lowercased()
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); FixtureProtocol.handler = nil; FixtureProtocol.statusCode = 200 }

        FixtureProtocol.statusCode = 200
        FixtureProtocol.handler = { _ in
            try JSONSerialization.data(withJSONObject: [
                "registration": [
                    "active": true,
                    "registration_id": registration,
                    "generation": 0,
                    "device_id": device
                ]
            ])
        }

        let authorizer = MlsRequestProofAuthorizer(session: session) {
            MlsRequestProofOwner(
                userId: "proof-user",
                deviceId: device,
                publicKey: identity.signaturePublicKey(),
                assertCurrent: {},
                registrationSignature: { try identity.deviceRegistrationSignature(deviceId: $0, projectId: $1, issuedAt: $2) },
                sign: { try identity.lorRequestSignature(contextJson: $0) }
            )
        }
        let authHeader = try fixtureAuthorization(project: project)

        let body4MiB = Data(repeating: 0x41, count: 4 * 1024 * 1024)
        let body8MiB = Data(repeating: 0x42, count: 8 * 1024 * 1024)
        let bodyOver8MiB = Data(repeating: 0x43, count: 8 * 1024 * 1024 + 1)

        // 1. 4 MiB ACCEPTED on both batch routes.
        for routePath in ["/v1/e2ee/channels/batch_external_join", "/v1/e2ee/channels/external_join/receipts/batch"] {
            var req = URLRequest(url: try XCTUnwrap(URL(string: "https://mls-proof.invalid\(routePath)")))
            req.httpMethod = "POST"
            req.httpBody = body4MiB
            req.setValue(device, forHTTPHeaderField: "X-Device-ID")
            req.setValue(authHeader, forHTTPHeaderField: "Authorization")

            let done = expectation(description: "4MiB accepted on \(routePath)")
            authorizer.authorize(req) { result in
                defer { done.fulfill() }
                switch result {
                case .success(let signed):
                    XCTAssertNotNil(signed.value(forHTTPHeaderField: "X-Ermis-MLS-Proof"))
                case .failure(let error):
                    XCTFail("4 MiB must be accepted on batch route \(routePath), got \(error)")
                }
            }
            wait(for: [done], timeout: 10)
        }

        // 2. Exact 8 MiB ACCEPTED on batch_external_join.
        do {
            var req = URLRequest(url: try XCTUnwrap(URL(string: "https://mls-proof.invalid/v1/e2ee/channels/batch_external_join")))
            req.httpMethod = "POST"
            req.httpBody = body8MiB
            req.setValue(device, forHTTPHeaderField: "X-Device-ID")
            req.setValue(authHeader, forHTTPHeaderField: "Authorization")

            let done = expectation(description: "8MiB boundary accepted")
            authorizer.authorize(req) { result in
                defer { done.fulfill() }
                XCTAssertNotNil(try? result.get().value(forHTTPHeaderField: "X-Ermis-MLS-Proof"))
            }
            wait(for: [done], timeout: 10)
        }

        // 3. > 8 MiB (8 MiB + 1 byte) REJECTED on both batch routes.
        for routePath in ["/v1/e2ee/channels/batch_external_join", "/v1/e2ee/channels/external_join/receipts/batch"] {
            var req = URLRequest(url: try XCTUnwrap(URL(string: "https://mls-proof.invalid\(routePath)")))
            req.httpMethod = "POST"
            req.httpBody = bodyOver8MiB
            req.setValue(device, forHTTPHeaderField: "X-Device-ID")
            req.setValue(authHeader, forHTTPHeaderField: "Authorization")

            let done = expectation(description: ">8MiB rejected on \(routePath)")
            authorizer.authorize(req) { result in
                defer { done.fulfill() }
                if case .success = result {
                    XCTFail("> 8 MiB body must be rejected on \(routePath)")
                }
            }
            wait(for: [done], timeout: 10)
        }

        // 4. Non-batch single /external_join preserves existing 3 MiB ceiling (rejects 4 MiB).
        do {
            var req = URLRequest(url: try XCTUnwrap(URL(string: "https://mls-proof.invalid/v1/e2ee/channels/team/\(project):scope/external_join")))
            req.httpMethod = "POST"
            req.httpBody = body4MiB
            req.setValue(device, forHTTPHeaderField: "X-Device-ID")
            req.setValue(authHeader, forHTTPHeaderField: "Authorization")

            let done = expectation(description: "4MiB rejected on non-batch external_join")
            authorizer.authorize(req) { result in
                defer { done.fulfill() }
                if case .success = result {
                    XCTFail("4 MiB body must remain rejected on non-batch single /external_join (3 MiB cap)")
                }
            }
            wait(for: [done], timeout: 10)
        }
    }

}
