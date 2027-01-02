//
// Copyright 2025 Ermis Inc.
//

import Foundation

public
struct ErmisErrorPayload: Decodable {
    /// An ermis api error code.
    public let ermisCode: Int
    /// Whether the JSON payload explicitly carried an `ermis_code` field (`B02-IOS-01`).
    public let hasExplicitErmisCode: Bool
    /// A error message.
    public let message: String
    /// Raw machine-readable Bellboy error `reason` (e.g. `mls_device_unauthorized`,
    /// `key_package_idempotency_replay_unavailable`, `key_package_idempotency_conflict`,
    /// `resync_cooldown_exceeded`).
    public let reason: String?
    /// Optional server-advised cooldown delay in seconds (e.g. HTTP `429 resync_cooldown_exceeded`).
    public let retryAfterSeconds: UInt64?
    /// A channel conditions if have
    public let channelCondtions: [ChannelConditionPayload]?
    let mlsRebootstrapState: MlsRebootstrapState?
    let mlsRebootstrapReason: MlsRebootstrapReason?
    let mlsRebootstrapRetryable: Bool?
    let expectedGeneration: Int?
    let currentGeneration: Int?
    let currentEpoch: Int?
    let operationKey: String?

    enum CodingKeys: String, CodingKey {
        case ermisCode = "ermis_code"
        case message
        case retryAfterSeconds = "retry_after_seconds"
        case channelConditions = "channel_conditions"
        case mlsRebootstrapState = "state"
        case mlsRebootstrapReason = "reason"
        case mlsRebootstrapRetryable = "retryable"
        case expectedGeneration = "expected_generation"
        case currentGeneration = "current_generation"
        case currentEpoch = "current_epoch"
        case operationKey = "operation_key"
    }

    public
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedCode = try container.decodeIfPresent(Int.self, forKey: .ermisCode)
        let decodedMessage = try container.decodeIfPresent(String.self, forKey: .message)
        let decodedReason = try container.decodeIfPresent(String.self, forKey: .mlsRebootstrapReason)
        let decodedState = try container.decodeIfPresent(
            MlsRebootstrapState.self,
            forKey: .mlsRebootstrapState
        )
        guard decodedCode != nil || decodedMessage != nil || decodedReason != nil || decodedState != nil else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Missing error discriminator fields in ErmisErrorPayload"
                )
            )
        }
        self.ermisCode = decodedCode ?? -1
        self.hasExplicitErmisCode = decodedCode != nil
        self.message = decodedMessage ?? decodedReason ?? ""
        self.reason = decodedReason
        self.retryAfterSeconds = try container.decodeIfPresent(UInt64.self, forKey: .retryAfterSeconds)
        self.channelCondtions = try container.decodeIfPresent([ChannelConditionPayload].self,
                                                              forKey: .channelConditions)
        self.mlsRebootstrapState = decodedState
        self.mlsRebootstrapReason = decodedReason.flatMap(MlsRebootstrapReason.init(rawValue:))
        self.mlsRebootstrapRetryable = try container.decodeIfPresent(
            Bool.self,
            forKey: .mlsRebootstrapRetryable
        )
        self.expectedGeneration = try container.decodeIfPresent(Int.self, forKey: .expectedGeneration)
        self.currentGeneration = try container.decodeIfPresent(Int.self, forKey: .currentGeneration)
        self.currentEpoch = try container.decodeIfPresent(Int.self, forKey: .currentEpoch)
        self.operationKey = try container.decodeIfPresent(String.self, forKey: .operationKey)
    }

    init(ermisCode: Int, message: String, reason: String? = nil, retryAfterSeconds: UInt64? = nil) {
        self.ermisCode = ermisCode
        self.hasExplicitErmisCode = true
        self.message = message
        self.reason = reason
        self.retryAfterSeconds = retryAfterSeconds
        self.channelCondtions = nil
        self.mlsRebootstrapState = nil
        self.mlsRebootstrapReason = reason.flatMap(MlsRebootstrapReason.init(rawValue:))
        self.mlsRebootstrapRetryable = nil
        self.expectedGeneration = nil
        self.currentGeneration = nil
        self.currentEpoch = nil
        self.operationKey = nil
    }

    public
    var description: String {
        "Ermis api error - #\(ermisCode) message: \(message)"
    }
}

public
struct WebSocketErrorPayload: LocalizedError, Decodable {
    enum CodingKeys: String, CodingKey {
        case code
        case message
        case statusCode = "StatusCode"
    }

    /// An error code.
    public let code: Int
    /// An error message.
    public let message: String
    /// A http status code.
    public let statusCode: Int
}
