//
// Copyright 2025 Ermis Inc.
//

import Foundation
import ErmisShared

/// The protocol which decoding incoming URL request response.
protocol RequestDecoder {
    /// Decodes an incoming URL request response.
    ///
    /// - Parameters:
    ///   - data: The response data.
    ///   - response: The response object from the network.
    ///   - error: An error object returned by the data task.
    ///
    /// - Throws: An error if the decoding fails.
    func decodeRequestResponse<ResponseType: Decodable>(data: Data?, response: URLResponse?, error: Error?) throws -> ResponseType
    func decodeSSEMessage<ResponseType: Decodable>(message: String?) throws -> ResponseType
}

/// The default implementation of `RequestDecoder`.
struct DefaultRequestDecoder: RequestDecoder {
    func decodeRequestResponse<ResponseType: Decodable>(data: Data?, response: URLResponse?, error: Error?) throws -> ResponseType {
        // Handle the error
        if let error {
            switch (error as NSError).code {
            case NSURLErrorCancelled:
                log.info("The request was cancelled.", subsystems: .httpRequests)
            case NSURLErrorNetworkConnectionLost:
                log.info("The network connection was lost.", subsystems: .httpRequests)
            default:
                log.error("[API_REQUEST] state=transport_failed category=network", subsystems: .httpRequests)
            }

            throw error
        }

        // Bellboy's JWT middleware can return a bodyless 401 before a handler
        // produces an Ermis error envelope. Renewal must not depend on that body.
        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 401 {
            throw ClientError.ExpiredToken()
        }

        guard var data = data else {
            throw ClientError.ResponseBodyEmpty()
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ClientError.Unexpected("Expected an HTTP response.")
        }

        if httpResponse.statusCode == 400, httpResponse.url?.path == "/v1/e2ee/key_packages",
           let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           value["reason"] as? String == "key_package_validation_failed",
           let batchId = value["batch_id"] as? String, UUID(uuidString: batchId) != nil,
           let errors = value["errors"] as? [Any], (1...100).contains(errors.count) {
            throw MlsKeyPackageUploadRejection(batchId: batchId)
        }

        if httpResponse.statusCode == 426,
           let upgradePayload = ClientUpgradeRequiredPayload.decodeIfMatching(from: data) {
            log.warning(
                "[API_REQUEST] state=client_upgrade_required http_status=426 action=\(upgradePayload.updateAction.logToken)",
                subsystems: .httpRequests
            )
            throw ClientError.ClientUpgradeRequired(payload: upgradePayload)
        }

        // Handler ermis api error.
        // B02-IOS-01: On HTTP 2xx responses, ONLY treat a decoded `ErmisErrorPayload` as an error
        // when it carries an explicit `ermis_code` discriminator so valid 200 MLS generation,
        // claim, complete, receipt, or message-bearing payloads are NEVER misclassified as errors!
        // On non-2xx responses, allow relaxed structured `reason`/`state`/`message` Bellboy errors
        // (preserving 403 `mls_device_unauthorized`, 409 idempotency errors, and 401 refresh).
        let isHttpSuccess = (200...299).contains(httpResponse.statusCode)
        if let ermisErrorPayload = try? JSONDecoder.default.decode(ErmisErrorPayload.self, from: data),
           (!isHttpSuccess || ermisErrorPayload.hasExplicitErmisCode) {
            let ermisApiError: ErmisApiError
            ermisApiError = ErmisApiError(
                payload: ermisErrorPayload,
                httpStatusCode: httpResponse.statusCode,
                retryAfterHeader: httpResponse.value(forHTTPHeaderField: "Retry-After")
            )
            if ermisApiError.isInvalidTokenError {
                log.info("Request failed because of an experied token.", subsystems: .httpRequests)
                throw ClientError.ExpiredToken()
            }
            
            log
                .error(
                    "[API_REQUEST] state=server_failed http_status=\(httpResponse.statusCode) api_code=\(ermisApiError.code)",
                    subsystems: .httpRequests
                )
            throw ClientError(with: ermisApiError)
        }

        // Handler http error (including USS ErrorDetail JSON `{ "error": "...", "description": "..." }`).
        guard httpResponse.statusCode < 300 else {
            var resolvedMessage = "Http status code \(httpResponse.statusCode) is not valid."
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let errorCode = (json["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let description = (json["description"] as? String ?? json["message"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                switch (errorCode, description) {
                case let (code?, desc?) where !code.isEmpty && !desc.isEmpty && code != desc:
                    resolvedMessage = "\(code): \(desc)"
                case let (_, desc?) where !desc.isEmpty:
                    resolvedMessage = desc
                case let (code?, _) where !code.isEmpty:
                    resolvedMessage = code
                default:
                    break
                }
            }
            throw ErmisApiError(type: .unknown,
                                statusCode: httpResponse.statusCode,
                                message: resolvedMessage,
                                retryAfterHeader: httpResponse.value(forHTTPHeaderField: "Retry-After"))
        }

        if let responseAsData = data as? ResponseType {
            return responseAsData
        }

        do {
            if data.isEmpty {
                data = Data("{}".utf8)
            }
            let decodedPayload = try JSONDecoder.default.decode(ResponseType.self, from: data)
            return decodedPayload
        } catch {
            log.error("[API_REQUEST] state=decode_failed category=response_schema", subsystems: .httpRequests)
            throw error
        }
    }

    func decodeSSEMessage<ResponseType: Decodable>(message: String?) throws -> ResponseType {
        guard let message = message, let data = message.data(using: .utf8) else {
            throw ClientError.ResponseBodyEmpty()
        }

        do {
            let decodedPayload = try JSONDecoder.default.decode(ResponseType.self, from: data)
            return decodedPayload
        } catch {
            log.error("[API_REQUEST] state=decode_failed category=sse_schema", subsystems: .httpRequests)
            throw error
        }
    }
}

public extension ClientError {
    class ExpiredToken: ClientError {}
    class RefreshingToken: ClientError {}
    class TokenRefreshed: ClientError {}
    class TokenRefreshRetryLimitExceeded: ClientError {
        public override var localizedDescription: String {
            "The server rejected the token after the maximum number of refresh attempts."
        }
    }
    class RefreshTokenExpired: ClientError {}
    class ConnectionError: ClientError {}
    class ResponseBodyEmpty: ClientError {
        public override var localizedDescription: String { "Response body is empty." }
    }

    static let temporaryErrors: Set<Int> = [
        NSURLErrorCancelled,
        NSURLErrorNetworkConnectionLost,
        NSURLErrorTimedOut,
        NSURLErrorCannotFindHost,
        NSURLErrorCannotConnectToHost,
        NSURLErrorNetworkConnectionLost,
        NSURLErrorDNSLookupFailed,
        NSURLErrorNotConnectedToInternet,
        NSURLErrorBadServerResponse,
        NSURLErrorUserCancelledAuthentication,
        NSURLErrorCannotLoadFromNetwork,
        NSURLErrorDataNotAllowed
    ]

    // returns true if the error is related to a temporary condition
    // you can use this to check if it makes sense to retry an API call
    static func isEphemeral(error: Error) -> Bool {
        if temporaryErrors.contains((error as NSError).code) {
            return true
        }

        if error.isRateLimitError {
            return true
        }

        return false
    }
}
