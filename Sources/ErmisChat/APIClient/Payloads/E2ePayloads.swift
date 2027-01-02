//
// Copyright 2025 Ermis Inc.
//

import Foundation

struct E2eeMlsRolloutTelemetryPayload: Decodable {
    let accepted: Int
}

/// Request body for uploading KeyPackages.
public struct UploadKeyPackagesRequestBody: Encodable {
    /// TLS-serialized KeyPackages as arrays of bytes.
    public let keyPackages: [[UInt8]]

    public init(keyPackages: [[UInt8]]) {
        self.keyPackages = keyPackages
    }

    enum CodingKeys: String, CodingKey {
        case keyPackages = "key_packages"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeE2eeByteVector(keyPackages, forKey: .keyPackages)
    }
}

/// Response payload after uploading KeyPackages.
public class UploadKeyPackagesPayload: Decodable {
    /// Number of KeyPackages stored in this request.
    public let stored: Int
    /// Total remaining KeyPackages available for the device.
    public let totalRemaining: Int
    /// Server-owned inventory target for this device.
    public let target: Int
    /// Server-owned threshold at or below which a durable refill demand exists.
    public let lowWatermark: Int
    /// Exact delta required to restore the current server target.
    public let requestedDelta: Int
    /// Durable demand generation. `nil` means no refill demand is active.
    public let refillGeneration: Int?
    public let batchId: String
    public let validationVersion: Int

    enum CodingKeys: String, CodingKey {
        case stored
        case totalRemaining = "total_remaining"
        case target
        case lowWatermark = "low_watermark"
        case requestedDelta = "requested_delta"
        case refillGeneration = "refill_generation"
        case batchId = "batch_id"
        case validationVersion = "validation_version"
    }
}

/// Response payload for remaining KeyPackages count (`GET /v1/e2ee/key_packages/count`).
///
/// Legacy fields (`remaining`, `target`, `low_watermark`, `requested_delta`, `refill_generation`,
/// `signer_recovery_required`) are always preserved. Additive v2 owner health inventory fields
/// (`usable_count`, `expiring_count`, `expiry_unknown_count`, `earliest_expiry_at`, `pool_status`,
/// `recommended_action`, `next_check_after_seconds`) decode tolerantly so old Bellboy servers
/// continue working without error (`B05 #16`).
public class KeyPackagesCountPayload: Decodable {
    /// Number of remaining KeyPackages available for the current device.
    public let remaining: Int
    /// Additive v2: usable KeyPackage count for the current device (equals `remaining` on v2 Bellboy).
    public let usableCount: Int?
    /// Additive v2: non-consumed valid KeyPackages nearing expiry (`now < not_after < usable_after`).
    public let expiringCount: Int?
    /// Additive v2: non-consumed KeyPackages with `metadata_status = 'expiry_unknown'`.
    public let expiryUnknownCount: Int?
    /// Additive v2: earliest RFC3339 UTC expiry timestamp across the usable pool (`nil` when empty or legacy).
    public let earliestExpiryAt: String?
    public let target: Int
    public let lowWatermark: Int
    public let signerRecoveryRequired: Bool?
    public let requestedDelta: Int
    public let refillGeneration: Int?
    /// Additive v2: `"healthy" | "low" | "critical" | "recovery_required"`.
    public let poolStatus: String?
    /// Additive v2: `"none" | "refill" | "rotate_and_refill"`.
    public let recommendedAction: String?
    /// Additive v2: server-advised continuation interval in seconds until the next health check.
    public let nextCheckAfterSeconds: Int?

    /// Authoritative usable KeyPackage count, preferring v2 `usable_count` when present.
    public var effectiveUsableCount: Int {
        usableCount ?? remaining
    }

    public init(
        remaining: Int,
        usableCount: Int? = nil,
        expiringCount: Int? = nil,
        expiryUnknownCount: Int? = nil,
        earliestExpiryAt: String? = nil,
        target: Int,
        lowWatermark: Int,
        signerRecoveryRequired: Bool? = nil,
        requestedDelta: Int,
        refillGeneration: Int? = nil,
        poolStatus: String? = nil,
        recommendedAction: String? = nil,
        nextCheckAfterSeconds: Int? = nil
    ) {
        self.remaining = remaining
        self.usableCount = usableCount
        self.expiringCount = expiringCount
        self.expiryUnknownCount = expiryUnknownCount
        self.earliestExpiryAt = earliestExpiryAt
        self.target = target
        self.lowWatermark = lowWatermark
        self.signerRecoveryRequired = signerRecoveryRequired
        self.requestedDelta = requestedDelta
        self.refillGeneration = refillGeneration
        self.poolStatus = poolStatus
        self.recommendedAction = recommendedAction
        self.nextCheckAfterSeconds = nextCheckAfterSeconds
    }

    enum CodingKeys: String, CodingKey {
        case remaining
        case usableCount = "usable_count"
        case expiringCount = "expiring_count"
        case expiryUnknownCount = "expiry_unknown_count"
        case earliestExpiryAt = "earliest_expiry_at"
        case target
        case lowWatermark = "low_watermark"
        case signerRecoveryRequired = "signer_recovery_required"
        case requestedDelta = "requested_delta"
        case refillGeneration = "refill_generation"
        case poolStatus = "pool_status"
        case recommendedAction = "recommended_action"
        case nextCheckAfterSeconds = "next_check_after_seconds"
    }

    public required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        remaining = try container.decode(Int.self, forKey: .remaining)
        usableCount = try container.decodeIfPresent(Int.self, forKey: .usableCount)
        expiringCount = try container.decodeIfPresent(Int.self, forKey: .expiringCount)
        expiryUnknownCount = try container.decodeIfPresent(Int.self, forKey: .expiryUnknownCount)
        earliestExpiryAt = try container.decodeIfPresent(String.self, forKey: .earliestExpiryAt)
        target = try container.decode(Int.self, forKey: .target)
        lowWatermark = try container.decode(Int.self, forKey: .lowWatermark)
        signerRecoveryRequired = try container.decodeIfPresent(Bool.self, forKey: .signerRecoveryRequired)
        requestedDelta = try container.decode(Int.self, forKey: .requestedDelta)
        refillGeneration = try container.decodeIfPresent(Int.self, forKey: .refillGeneration)
        poolStatus = try container.decodeIfPresent(String.self, forKey: .poolStatus)
        recommendedAction = try container.decodeIfPresent(String.self, forKey: .recommendedAction)
        nextCheckAfterSeconds = try container.decodeIfPresent(Int.self, forKey: .nextCheckAfterSeconds)
    }
}

/// A single KeyPackage entry returned when consuming KeyPackages for a user.
public class KeyPackageEntry: Decodable {
    /// TLS-serialized KeyPackage as an array of bytes.
    public let keyPackage: [UInt8]
    /// The device identifier this KeyPackage belongs to.
    public let deviceId: String

    enum CodingKeys: String, CodingKey {
        case keyPackage = "key_package"
        case deviceId = "device_id"
    }

    public required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keyPackage = try container.decodeE2eeBytes(forKey: .keyPackage)
        deviceId = try container.decode(String.self, forKey: .deviceId)
    }
}

/// KeyPackages grouped by user, as returned when consuming KeyPackages for multiple members.
public class MemberKeyPackages: Decodable {
    /// The user's identifier.
    public let userId: String
    /// One KeyPackage per device of the user.
    public let keyPackages: [KeyPackageEntry]

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case keyPackages = "key_packages"
    }
}

/// Request body for consuming KeyPackages in an existing channel (`POST /v1/e2ee/channels/{type}/{id}/key_packages`).
public struct ConsumeKeyPackagesRequestBody: Encodable {
    public let targetUserIds: [String]?
    public let purpose: KeyPackageConsumePurpose?
    public let projectId: String?
    public let idempotencyKey: String?

    public init(
        targetUserIds: [String] = [],
        purpose: KeyPackageConsumePurpose? = nil,
        projectId: String? = nil,
        idempotencyKey: String? = nil
    ) {
        self.targetUserIds = targetUserIds.isEmpty ? nil : targetUserIds
        self.purpose = purpose
        self.projectId = KeyPackageIdempotency.validUuidOrNil(projectId)
        self.idempotencyKey = idempotencyKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false ? idempotencyKey?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    enum CodingKeys: String, CodingKey {
        case targetUserIds = "target_user_ids"
        case purpose
        case projectId = "project_id"
        case idempotencyKey = "idempotency_key"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let targets = targetUserIds, !targets.isEmpty {
            try container.encode(targets, forKey: .targetUserIds)
        }
        try container.encodeIfPresent(purpose?.rawValue, forKey: .purpose)
        try container.encodeIfPresent(projectId, forKey: .projectId)
        try container.encodeIfPresent(idempotencyKey, forKey: .idempotencyKey)
    }
}

/// Request body for batch-consuming KeyPackages by user IDs (`POST /v1/e2ee/key_packages/batch`).
public struct ConsumeKeyPackagesBatchRequestBody: Encodable {
    /// The list of user IDs whose KeyPackages should be consumed.
    public let userIds: [String]
    public let purpose: KeyPackageConsumePurpose?
    public let cid: String?
    public let parentCid: String?
    public let countPerDevice: Int?
    public let projectId: String?
    public let idempotencyKey: String?

    public init(userIds: [String]) {
        self.userIds = userIds
        self.purpose = nil
        self.cid = nil
        self.parentCid = nil
        self.countPerDevice = nil
        self.projectId = nil
        self.idempotencyKey = nil
    }

    public init(
        userIds: [String],
        purpose: KeyPackageConsumePurpose?,
        cid: String? = nil,
        parentCid: String? = nil,
        countPerDevice: Int? = nil,
        projectId: String? = nil,
        idempotencyKey: String? = nil
    ) {
        let cleanCid = cid?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? cid?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let cleanParentCid = parentCid?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? parentCid?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        self.userIds = userIds
        self.purpose = purpose
        // B02-IOS-04: Bellboy rejects differing `cid` + `parent_cid` on `create_gated_topic`
        // (`kp_authorization.rs:360-370`). Keep child `cid` strictly in local idempotency scope
        // and omit wire `cid` whenever `parent_cid` is supplied for `create_gated_topic`.
        if purpose == .createGatedTopic, cleanParentCid != nil {
            self.cid = nil
        } else {
            self.cid = cleanCid
        }
        self.parentCid = cleanParentCid
        self.countPerDevice = (countPerDevice ?? 1) > 1 ? countPerDevice : nil
        self.projectId = KeyPackageIdempotency.validUuidOrNil(projectId)
        self.idempotencyKey = idempotencyKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false ? idempotencyKey?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    enum CodingKeys: String, CodingKey {
        case userIds = "user_ids"
        case purpose
        case cid
        case parentCid = "parent_cid"
        case countPerDevice = "count_per_device"
        case projectId = "project_id"
        case idempotencyKey = "idempotency_key"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(userIds, forKey: .userIds)
        try container.encodeIfPresent(purpose?.rawValue, forKey: .purpose)
        try container.encodeIfPresent(cid, forKey: .cid)
        try container.encodeIfPresent(parentCid, forKey: .parentCid)
        if let count = countPerDevice, count > 1 {
            try container.encode(count, forKey: .countPerDevice)
        }
        try container.encodeIfPresent(projectId, forKey: .projectId)
        try container.encodeIfPresent(idempotencyKey, forKey: .idempotencyKey)
    }
}

/// Per-member KeyPackage consume outcome returned by Bellboy.
public struct MemberKeyPackageOutcomePayload: Decodable {
    public let userId: String
    public let outcome: String

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case outcome
    }
}

/// Response payload when consuming KeyPackages for multiple target users.
public class ConsumeKeyPackagesPayload: Decodable {
    /// KeyPackages grouped per member.
    public let members: [MemberKeyPackages]
    /// Optional per-member outcomes (present on Bellboy `/key_packages` and `/key_packages/batch`).
    public let outcomes: [MemberKeyPackageOutcomePayload]?
    /// True when Bellboy switched a >100-member Team/Topic to solo deferred External Join bootstrap (Q5=A).
    public let deferredExternalJoin: Bool?
    /// Total eligible active member count reported by Bellboy.
    public let eligibleMemberCount: Int?

    enum CodingKeys: String, CodingKey {
        case members
        case outcomes
        case deferredExternalJoin = "deferred_external_join"
        case eligibleMemberCount = "eligible_member_count"
    }

    public required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        members = try container.decode([MemberKeyPackages].self, forKey: .members)
        outcomes = try container.decodeIfPresent([MemberKeyPackageOutcomePayload].self, forKey: .outcomes)
        deferredExternalJoin = try container.decodeIfPresent(Bool.self, forKey: .deferredExternalJoin)
        eligibleMemberCount = try container.decodeIfPresent(Int.self, forKey: .eligibleMemberCount)
    }
}

/// Response payload for GET /group_info.
/// Extends the standard ChannelPayload with GroupInfo-specific fields.
public struct ExternalJoinPrerequisitePayload: Decodable, Equatable, Sendable {
    public let reason: String

    public init(reason: String) {
        self.reason = reason
    }
}

public class GroupInfoPayload: Decodable {
    /// The full channel state (channel details, messages, members, etc.).
    let channel: ChannelPayload
    /// TLS-serialized GroupInfo bytes stored for this channel.
    public let groupInfo: [UInt8]
    /// The MLS epoch at which this GroupInfo was produced.
    public let epoch: Int
    public let groupGeneration: Int
    public let groupId: [UInt8]?
    public let hash: String
    /// `true` when `groupInfo.epoch < channel.mlsEpoch`, meaning the stored GroupInfo is outdated.
    public let isStale: Bool
    public let externalJoinPrerequisite: ExternalJoinPrerequisitePayload?

    func isValidExternalJoinIdentity(installedGeneration: Int) -> Bool {
        groupGeneration >= installedGeneration && groupGeneration >= 0 &&
            groupGeneration <= 9_007_199_254_740_991 && epoch >= 0 && epoch < 9_007_199_254_740_991 &&
            (groupId.map { (1...255).contains($0.count) } ?? (groupGeneration == 0))
    }

    var authorizesActiveMemberRecovery: Bool {
        !isStale && externalJoinPrerequisite?.reason == "active_member_recovery"
    }

    enum CodingKeys: String, CodingKey {
        case groupInfo = "group_info"
        case epoch
        case groupGeneration = "group_generation"
        case groupId = "group_id"
        case hash
        case isStale = "is_stale"
        case externalJoinPrerequisite = "external_join_prerequisite"
    }

    public required init(from decoder: any Decoder) throws {
        self.channel = try ChannelPayload(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.groupInfo = try container.decodeE2eeBytes(forKey: .groupInfo)
        self.epoch = try container.decode(Int.self, forKey: .epoch)
        self.groupGeneration = try container.decodeIfPresent(Int.self, forKey: .groupGeneration) ?? 0
        self.groupId = try container.decodeE2eeBytesIfPresent(forKey: .groupId)
        self.hash = try container.decode(String.self, forKey: .hash)
        self.isStale = try container.decodeIfPresent(Bool.self, forKey: .isStale) ?? false
        self.externalJoinPrerequisite = try container.decodeIfPresent(
            ExternalJoinPrerequisitePayload.self, forKey: .externalJoinPrerequisite
        )
    }
}

enum MlsRebootstrapState: String, Codable, Equatable {
    case repairing
    case eligible
    case preparing
    case activated
    case cancelledRepairWon = "cancelled_repair_won"
    case preparationFailedRetryable = "preparation_failed_retryable"
    case deliveryFailedRetryable = "delivery_failed_retryable"
    case upgradeRequired = "upgrade_required"
    case incompatibleServerClient = "incompatible_server_client"
}

enum MlsRebootstrapReason: String, Codable, Equatable {
    case groupInfoMissing = "group_info_missing"
    case groupInfoStale = "group_info_stale"
    case groupInfoInvalid = "group_info_invalid"
    case repairWindowOpen = "repair_window_open"
    case repairTimeoutElapsed = "repair_timeout_elapsed"
    case repairWonRace = "repair_won_race"
    case leaseUnavailable = "lease_unavailable"
    case leaseExpired = "lease_expired"
    case membershipChanged = "membership_changed"
    case generationChanged = "generation_changed"
    case operationConflict = "operation_conflict"
    case featureDisabled = "feature_disabled"
    case clientUpgradeRequired = "client_upgrade_required"
    case unsupportedProtocolVersion = "unsupported_protocol_version"
    case infrastructureUnavailable = "infrastructure_unavailable"
    case deliveryPending = "delivery_pending"
    case historyIncomplete = "history_incomplete"
}

struct MlsRebootstrapCapabilityPayload: Decodable, Equatable {
    static let currentProtocolVersion = 1

    let protocolVersion: Int
    let automaticEnabled: Bool
    let repairTimeoutSeconds: Int
    let maxGroupInfoBytes: Int
    let maxRatchetTreeBytes: Int
    let maxWelcomeRecipients: Int
    let maxWelcomeBytes: Int

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case automaticEnabled = "automatic_enabled"
        case repairTimeoutSeconds = "repair_timeout_seconds"
        case maxGroupInfoBytes = "max_group_info_bytes"
        case maxRatchetTreeBytes = "max_ratchet_tree_bytes"
        case maxWelcomeRecipients = "max_welcome_recipients"
        case maxWelcomeBytes = "max_welcome_bytes"
    }
}

struct MlsGenerationStatePayload: Decodable, Equatable {
    let groupGeneration: Int
    let groupId: [UInt8]?
    let currentEpoch: Int
    let membershipVersion: String
    let state: MlsRebootstrapState
    let reason: MlsRebootstrapReason
    let retryable: Bool
    let firstUnresolvedAt: Date?
    let incidentDeadlineAt: Date?
    let capability: MlsRebootstrapCapabilityPayload
    let recoveryControl: MlsRecoveryControl?

    func isValidIdentity(installedGeneration: Int) -> Bool {
        let maximumSafeInteger = 9_007_199_254_740_991
        return (0...maximumSafeInteger).contains(groupGeneration)
            && (0...maximumSafeInteger).contains(currentEpoch)
            && groupGeneration >= installedGeneration
            && (groupId.map { (1...255).contains($0.count) } ?? (groupGeneration == 0))
    }

    func requiresAuthoritativeJoin(installedGeneration: Int, groupLoaded: Bool) -> Bool {
        isValidIdentity(installedGeneration: installedGeneration)
            && [.activated, .deliveryFailedRetryable].contains(state)
            && (groupGeneration > installedGeneration || (groupGeneration > 0 && !groupLoaded))
    }

    enum CodingKeys: String, CodingKey {
        case groupGeneration = "group_generation"
        case groupId = "group_id"
        case currentEpoch = "current_epoch"
        case membershipVersion = "membership_version"
        case state
        case reason
        case retryable
        case firstUnresolvedAt = "first_unresolved_at"
        case incidentDeadlineAt = "incident_deadline_at"
        case capability
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        groupGeneration = try container.decode(Int.self, forKey: .groupGeneration)
        groupId = try container.decodeE2eeBytesIfPresent(forKey: .groupId)
        currentEpoch = try container.decode(Int.self, forKey: .currentEpoch)
        membershipVersion = try container.decode(String.self, forKey: .membershipVersion)
        state = try container.decode(MlsRebootstrapState.self, forKey: .state)
        reason = try container.decode(MlsRebootstrapReason.self, forKey: .reason)
        retryable = try container.decode(Bool.self, forKey: .retryable)
        firstUnresolvedAt = try container.decodeIfPresent(Date.self, forKey: .firstUnresolvedAt)
        incidentDeadlineAt = try container.decodeIfPresent(Date.self, forKey: .incidentDeadlineAt)
        capability = try container.decode(MlsRebootstrapCapabilityPayload.self, forKey: .capability)
        recoveryControl = try MlsRecoveryControl.decodeIfPresent(from: decoder)
    }
}

struct MlsRebootstrapKeyPackagePayload: Decodable, Equatable {
    let keyPackageId: String
    let userId: String
    let deviceId: String
    let keyPackage: [UInt8]

    enum CodingKeys: String, CodingKey {
        case keyPackageId = "key_package_id"
        case userId = "user_id"
        case deviceId = "device_id"
        case keyPackage = "key_package"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keyPackageId = try container.decode(String.self, forKey: .keyPackageId)
        userId = try container.decode(String.self, forKey: .userId)
        deviceId = try container.decode(String.self, forKey: .deviceId)
        keyPackage = try container.decodeE2eeBytes(forKey: .keyPackage)
    }
}

struct MlsRebootstrapClaimPayload: Decodable, Equatable {
    let operationId: String
    let operationKey: String
    let expectedGeneration: Int
    let nextGeneration: Int
    let expectedEpoch: Int
    let membershipVersion: String
    let leaseToken: String
    let leaseExpiresAt: Date
    let incidentDeadlineAt: Date
    let state: MlsRebootstrapState
    let reason: MlsRebootstrapReason
    let retryable: Bool
    let recipientKeyPackages: [MlsRebootstrapKeyPackagePayload]

    enum CodingKeys: String, CodingKey {
        case operationId = "operation_id"
        case operationKey = "operation_key"
        case expectedGeneration = "expected_generation"
        case nextGeneration = "next_generation"
        case expectedEpoch = "expected_epoch"
        case membershipVersion = "membership_version"
        case leaseToken = "lease_token"
        case leaseExpiresAt = "lease_expires_at"
        case incidentDeadlineAt = "incident_deadline_at"
        case state
        case reason
        case retryable
        case recipientKeyPackages = "recipient_key_packages"
    }
}

struct MlsRebootstrapReceiptPayload: Decodable, Equatable {
    let operationId: String
    let operationKey: String
    let state: MlsRebootstrapState
    let reason: MlsRebootstrapReason
    let retryable: Bool
    let expectedGeneration: Int
    let currentGeneration: Int
    let currentEpoch: Int
    let groupId: [UInt8]?
    let membershipVersion: String
    let activatedAt: Date?
    let deliveryPending: Int

    enum CodingKeys: String, CodingKey {
        case operationId = "operation_id"
        case operationKey = "operation_key"
        case state
        case reason
        case retryable
        case expectedGeneration = "expected_generation"
        case currentGeneration = "current_generation"
        case currentEpoch = "current_epoch"
        case groupId = "group_id"
        case membershipVersion = "membership_version"
        case activatedAt = "activated_at"
        case deliveryPending = "delivery_pending"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        operationId = try container.decode(String.self, forKey: .operationId)
        operationKey = try container.decode(String.self, forKey: .operationKey)
        state = try container.decode(MlsRebootstrapState.self, forKey: .state)
        reason = try container.decode(MlsRebootstrapReason.self, forKey: .reason)
        retryable = try container.decode(Bool.self, forKey: .retryable)
        expectedGeneration = try container.decode(Int.self, forKey: .expectedGeneration)
        currentGeneration = try container.decode(Int.self, forKey: .currentGeneration)
        currentEpoch = try container.decode(Int.self, forKey: .currentEpoch)
        groupId = try container.decodeE2eeBytesIfPresent(forKey: .groupId)
        membershipVersion = try container.decode(String.self, forKey: .membershipVersion)
        activatedAt = try container.decodeIfPresent(Date.self, forKey: .activatedAt)
        deliveryPending = try container.decode(Int.self, forKey: .deliveryPending)
    }
}

struct GroupInfoRefreshRequestPayload: Codable, Equatable {
    let requestId: String
    let minimumEpoch: Int
    let deadlineAt: Date
    let expiresAt: Date
    let reason: String
    let attemptCount: Int
    let leaseToken: String?
    let leaseExpiresAt: Date?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case minimumEpoch = "minimum_epoch"
        case deadlineAt = "deadline_at"
        case expiresAt = "expires_at"
        case reason
        case attemptCount = "attempt_count"
        case leaseToken = "lease_token"
        case leaseExpiresAt = "lease_expires_at"
    }
}

struct GiPublicationMarker: Decodable {
    let request_id: String
    let group_generation: UInt64
    let epoch: UInt64
    let observed_hash: String?
}

struct GroupInfoRefreshResponsePayload: Decodable {
    let marker: GiPublicationMarker?
    let request: GroupInfoRefreshRequestPayload?
}

public struct E2ePayload: Codable, Equatable {
    let text: String
    let oldTexts: [MessageEditHistoryPayload]?
    let attachments: [MessageAttachmentPayload]
    /// Attachment manifests encrypted inside the MLS application payload. This is a distinct
    /// lane from legacy `MessageAttachmentPayload`: mixing the two representations in one
    /// message is rejected so a malformed E2EE manifest cannot silently become `.unknown`.
    public let e2eeAttachments: [E2eeAttachmentManifestV1]
    let stickerUrl: URL?
    /// Local-only metadata recovered from OpenMLS-authenticated AAD. It is deliberately omitted
    /// from MLS payload coding; sending it twice would create two competing wire representations.
    let authenticatedMetadata: E2eeAuthenticatedMessageMetadata?

    private enum CodingKeys: String, CodingKey {
        case text
        case attachments
        case stickerUrl = "sticker_url"
        case oldTexts = "old_texts"
    }

    /// iOS releases before the cross-platform payload contract was aligned used the synthesized
    /// Swift property name inside MLS ciphertext. Keep this decode-only lane so already-sent
    /// stickers remain readable, while every newly encrypted payload uses `sticker_url`.
    private enum LegacyCodingKeys: String, CodingKey {
        case stickerUrl
    }

    public static func == (lhs: E2ePayload, rhs: E2ePayload) -> Bool {
        lhs.text == rhs.text && lhs.oldTexts == rhs.oldTexts &&
            lhs.attachments == rhs.attachments &&
            lhs.e2eeAttachments == rhs.e2eeAttachments &&
            lhs.stickerUrl == rhs.stickerUrl &&
            lhs.authenticatedMetadata == rhs.authenticatedMetadata
    }

    init(
        text: String,
        attachments: [MessageAttachmentPayload],
        e2eeAttachments: [E2eeAttachmentManifestV1] = [],
        stickerUrl: URL?,
        authenticatedMetadata: E2eeAuthenticatedMessageMetadata? = nil,
        oldTexts: [MessageEditHistoryPayload]? = nil
    ) {
        self.text = text
        self.attachments = attachments
        self.e2eeAttachments = e2eeAttachments
        self.stickerUrl = stickerUrl
        self.authenticatedMetadata = authenticatedMetadata
        self.oldTexts = oldTexts
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try container.decode(String.self, forKey: .text)
        self.oldTexts = try container.decodeIfPresent([E2eeCaptionHistoryWire].self, forKey: .oldTexts)?.map(\.value)
        let wireAttachments = try container.decodeIfPresent(
            [E2ePayloadAttachmentWire].self,
            forKey: .attachments
        ) ?? []
        self.attachments = wireAttachments.compactMap(\.legacyAttachment)
        self.e2eeAttachments = wireAttachments.compactMap(\.e2eeManifest)
        guard attachments.isEmpty || e2eeAttachments.isEmpty else {
            throw E2ePayloadCodingError.mixedAttachmentLanes
        }
        if let canonicalStickerUrl = try container.decodeIfPresent(URL.self, forKey: .stickerUrl) {
            self.stickerUrl = canonicalStickerUrl
        } else {
            let legacyContainer = try decoder.container(keyedBy: LegacyCodingKeys.self)
            self.stickerUrl = try legacyContainer.decodeIfPresent(URL.self, forKey: .stickerUrl)
        }
        self.authenticatedMetadata = nil
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encodeIfPresent(oldTexts?.map(E2eeCaptionHistoryWire.init), forKey: .oldTexts)
        guard attachments.isEmpty || e2eeAttachments.isEmpty else {
            throw E2ePayloadCodingError.mixedAttachmentLanes
        }
        if e2eeAttachments.isEmpty {
            try container.encode(attachments, forKey: .attachments)
        } else {
            try container.encode(e2eeAttachments, forKey: .attachments)
        }
        try container.encodeIfPresent(stickerUrl, forKey: .stickerUrl)
    }

    func withAuthenticatedMetadata(_ metadata: E2eeAuthenticatedMessageMetadata?) -> Self {
        Self(
            text: text,
            attachments: attachments,
            e2eeAttachments: e2eeAttachments,
            stickerUrl: stickerUrl,
            authenticatedMetadata: metadata,
            oldTexts: oldTexts
        )
    }
}

/// MLS history uses the same ISO UTC wire representation regardless of the
/// surrounding encoder (native journals also use Foundation's plain encoder).
private struct E2eeCaptionHistoryWire: Codable {
    let value: MessageEditHistoryPayload
    init(_ value: MessageEditHistoryPayload) { self.value = value }
    private enum CodingKeys: String, CodingKey { case text; case createdAt = "created_at" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decode(String.self, forKey: .createdAt)
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = f.date(from: raw)
        if date == nil { f.formatOptions = [.withInternetDateTime]; date = f.date(from: raw) }
        guard let date else { throw DecodingError.dataCorruptedError(forKey: .createdAt, in: c, debugDescription: "Invalid caption history date") }
        value = .init(text: try c.decode(String.self, forKey: .text), createdAt: date)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try c.encode(value.text, forKey: .text)
        try c.encode(f.string(from: value.createdAt), forKey: .createdAt)
    }
}

struct E2eeAuthenticatedMessageMetadata: Codable, Equatable {
    let forwardCid: String?
    let forwardMessageId: String?
    let forwardParentCid: String?
    let attachmentIds: [String]
}

enum E2ePayloadCodingError: Error, Equatable {
    case mixedAttachmentLanes
}

/// Decodes the shared `attachments` JSON field without allowing an E2EE manifest to fall through
/// to the permissive legacy custom-attachment decoder. Presence of any V1 manifest discriminator
/// makes manifest decoding authoritative and therefore fail-closed when the object is malformed.
private enum E2ePayloadAttachmentWire: Decodable {
    case legacy(MessageAttachmentPayload)
    case e2ee(E2eeAttachmentManifestV1)

    private enum ManifestKeys: String, CodingKey {
        case version
        case attachmentId = "attachment_id"
        case assets
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: ManifestKeys.self)
        if container.contains(.version) || container.contains(.attachmentId) || container.contains(.assets) {
            self = .e2ee(try E2eeAttachmentManifestV1(from: decoder))
        } else {
            self = .legacy(try MessageAttachmentPayload(from: decoder))
        }
    }

    var legacyAttachment: MessageAttachmentPayload? {
        guard case .legacy(let attachment) = self else { return nil }
        return attachment
    }

    var e2eeManifest: E2eeAttachmentManifestV1? {
        guard case .e2ee(let manifest) = self else { return nil }
        return manifest
    }
}

// MARK: - E2eSync response

/// Composite cursor for POST /v1/e2ee/scope_sync: `{created_at, event_id}`.
///
/// `created_at` is an RFC3339 timestamp string; `event_id` breaks ties between events that
/// share the same timestamp so pagination never skips or replays a same-timestamp event.
/// Kept as strings end-to-end so the exact server cursor is echoed back verbatim.
public struct ScopeSyncCursorPayload: Codable, Equatable, Sendable {
    public let createdAt: String
    public let eventId: String

    public init(createdAt: String, eventId: String) {
        self.createdAt = createdAt
        self.eventId = eventId
    }

    enum CodingKeys: String, CodingKey {
        case createdAt = "created_at"
        case eventId = "event_id"
    }

    /// Compares cursors by exact RFC3339 instant (nanosecond precision) and then
    /// case-insensitive `event_id`. Fails closed (`false`) if either timestamp cannot
    /// be parsed, avoiding ASCII ordering bugs such as `'.' < 'Z'` when comparing
    /// `.001Z` against whole-second `Z` timestamps.
    public func isStrictlyAfter(_ other: ScopeSyncCursorPayload) -> Bool {
        guard let lhs = Self.parseRFC3339Timestamp(createdAt),
              let rhs = Self.parseRFC3339Timestamp(other.createdAt) else {
            return false
        }
        if lhs.seconds != rhs.seconds {
            return lhs.seconds > rhs.seconds
        }
        if lhs.nanoseconds != rhs.nanoseconds {
            return lhs.nanoseconds > rhs.nanoseconds
        }
        return eventId.lowercased() > other.eventId.lowercased()
    }

    static let maxValidRFC3339EpochSeconds: UInt64 = 253_402_300_799 // 9999-12-31T23:59:59Z

    static func parseRFC3339Timestamp(_ raw: String) -> (seconds: Int64, nanoseconds: Int32)? {
        let bytes = Array(raw.utf8)
        // Minimum RFC3339 timestamp: "YYYY-MM-DDTHH:MM:SSZ" (20 bytes)
        guard bytes.count >= 20 else { return nil }

        func digit(_ index: Int) -> Int64? {
            guard index < bytes.count else { return nil }
            let byte = bytes[index]
            guard byte >= 48 && byte <= 57 else { return nil }
            return Int64(byte - 48)
        }

        func parseDigits(start: Int, count: Int) -> Int64? {
            var value: Int64 = 0
            for offset in 0..<count {
                guard let d = digit(start + offset) else { return nil }
                value = value * 10 + d
            }
            return value
        }

        guard bytes[4] == 45, bytes[7] == 45, // '-'
              (bytes[10] == 84 || bytes[10] == 116 || bytes[10] == 32), // 'T', 't', or ' '
              bytes[13] == 58, bytes[16] == 58, // ':'
              let year = parseDigits(start: 0, count: 4),
              let month = parseDigits(start: 5, count: 2),
              let day = parseDigits(start: 8, count: 2),
              let hour = parseDigits(start: 11, count: 2),
              let minute = parseDigits(start: 14, count: 2),
              let second = parseDigits(start: 17, count: 2) else {
            return nil
        }

        guard month >= 1 && month <= 12,
              hour >= 0 && hour <= 23,
              minute >= 0 && minute <= 59,
              second >= 0 && second <= 60 else {
            return nil
        }

        let isLeapYear = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int64
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
        case 4, 6, 9, 11: maxDay = 30
        case 2: maxDay = isLeapYear ? 29 : 28
        default: return nil
        }
        guard day >= 1 && day <= maxDay else { return nil }

        var cursor = 19
        var nanoseconds: Int32 = 0
        if cursor < bytes.count && bytes[cursor] == 46 { // '.'
            cursor += 1
            let fracStart = cursor
            var scale: Int32 = 100_000_000
            while cursor < bytes.count, let d = digit(cursor) {
                if scale > 0 {
                    nanoseconds += Int32(d) * scale
                    scale /= 10
                }
                cursor += 1
            }
            guard cursor > fracStart else { return nil }
        }

        guard cursor < bytes.count else { return nil }
        let tzOffsetSeconds: Int64
        let tzByte = bytes[cursor]
        if tzByte == 90 || tzByte == 122 { // 'Z' or 'z'
            cursor += 1
            tzOffsetSeconds = 0
        } else if tzByte == 43 || tzByte == 45 { // '+' or '-'
            let sign: Int64 = tzByte == 43 ? 1 : -1
            guard cursor + 6 == bytes.count,
                  bytes[cursor + 3] == 58,
                  let tzHour = parseDigits(start: cursor + 1, count: 2),
                  let tzMinute = parseDigits(start: cursor + 4, count: 2),
                  tzHour <= 23, tzMinute <= 59 else {
                return nil
            }
            cursor += 6
            tzOffsetSeconds = sign * (tzHour * 3600 + tzMinute * 60)
        } else {
            return nil
        }
        guard cursor == bytes.count else { return nil }

        let days = daysFromCivil(year: year, month: month, day: day)
        let utcSeconds = days * 86_400 + hour * 3600 + minute * 60 + second - tzOffsetSeconds
        return (utcSeconds, nanoseconds)
    }

    private static func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func civilFromDays(_ z: Int64) -> (year: Int64, month: Int64, day: Int64) {
        let shifted = z + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let doe = shifted - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let year = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp + (mp < 10 ? 3 : -9)
        return (year + (month <= 2 ? 1 : 0), month, day)
    }

    /// Formats non-negative microseconds since Unix epoch into canonical RFC3339 UTC with
    /// exactly 6 fractional microsecond digits (`YYYY-MM-DDTHH:MM:SS.ffffffZ`) using pure
    /// 64-bit integer arithmetic (zero floating-point precision loss, zero local clock usage).
    static func formatRFC3339Micros(totalMicros: Int64) -> String? {
        guard totalMicros >= 0 else { return nil }
        let outSeconds = totalMicros / 1_000_000
        guard UInt64(outSeconds) <= maxValidRFC3339EpochSeconds else { return nil }
        let outMicros = Int(totalMicros % 1_000_000)
        let days = outSeconds / 86_400
        let remSeconds = outSeconds % 86_400
        let hour = Int(remSeconds / 3_600)
        let minute = Int((remSeconds % 3_600) / 60)
        let second = Int(remSeconds % 60)
        let (year, month, day) = civilFromDays(days)
        return String(
            format: "%04lld-%02lld-%02lldT%02d:%02d:%02d.%06dZ",
            year, month, day, hour, minute, second, outMicros
        )
    }
}

/// Inline canonical External Join receipt attached to `POST /v1/e2ee/channels/{type}/{id}/external_join`
/// `200 OK` responses (`B06`) and DEC084 batch external join / batch receipt responses (`B08`).
struct InlineExternalJoinReceiptPayload: Decodable, Sendable {
    let version: Int
    let operationId: String
    let cid: String
    let state: String
    let deliveryPending: Bool?
    let groupGeneration: UInt64?
    let epoch: UInt64?
    let groupId: String?
    let commitSha256: String?
    let groupInfoSha256: String?
    let eventId: String?
    let acceptedAt: String?
    let acceptanceContext: E2eeArchiveWire?

    enum CodingKeys: String, CodingKey {
        case version
        case operationId = "operation_id"
        case cid
        case state
        case deliveryPending = "delivery_pending"
        case groupGeneration = "group_generation"
        case epoch
        case groupId = "group_id"
        case commitSha256 = "commit_sha256"
        case groupInfoSha256 = "group_info_sha256"
        case eventId = "event_id"
        case acceptedAt = "accepted_at"
        case acceptanceContext = "acceptance_context"
    }

    init(
        version: Int,
        operationId: String,
        cid: String,
        state: String,
        deliveryPending: Bool? = false,
        groupGeneration: UInt64? = nil,
        epoch: UInt64? = nil,
        groupId: String? = nil,
        commitSha256: String? = nil,
        groupInfoSha256: String? = nil,
        eventId: String? = nil,
        acceptedAt: String? = nil,
        acceptanceContext: E2eeArchiveWire? = nil
    ) {
        self.version = version
        self.operationId = operationId
        self.cid = cid
        self.state = state
        self.deliveryPending = deliveryPending
        self.groupGeneration = groupGeneration
        self.epoch = epoch
        self.groupId = groupId
        self.commitSha256 = commitSha256
        self.groupInfoSha256 = groupInfoSha256
        self.eventId = eventId
        self.acceptedAt = acceptedAt
        self.acceptanceContext = acceptanceContext
    }
}

/// Server-authored canonical acceptance cursor returned on `POST /v1/e2ee/channels/{type}/{id}/external_join`
/// `200 OK` responses (`B06`).
///
/// NOTE: `acceptance_cursor` is NOT an atomic watermark of `e2ee_sync_index` (outbox delivery is
/// eventual); clients MUST apply `recommended_overlap_ms` + local `event_id`/`epoch` deduplication
/// and never disable required foreground/gap post-sync.
public struct ExternalJoinAcceptanceCursorPayload: Decodable, Equatable, Sendable {
    public static let defaultOverlapMs: Int64 = 2_000
    public static let maxOverlapMs: Int64 = 60_000
    public static let canonicalOrdering = "created_at_us_asc_event_id_asc"
    public static let zeroEventId = "00000000-0000-0000-0000-000000000000"

    public let createdAt: String
    public let eventId: String
    public let ordering: String?
    public let visibilityModel: String?
    public let recommendedOverlapMs: Int64?

    enum CodingKeys: String, CodingKey {
        case createdAt = "created_at"
        case eventId = "event_id"
        case ordering
        case visibilityModel = "visibility_model"
        case recommendedOverlapMs = "recommended_overlap_ms"
    }

    public init(
        createdAt: String,
        eventId: String,
        ordering: String? = nil,
        visibilityModel: String? = nil,
        recommendedOverlapMs: Int64? = nil
    ) {
        self.createdAt = createdAt
        self.eventId = eventId
        self.ordering = ordering
        self.visibilityModel = visibilityModel
        self.recommendedOverlapMs = recommendedOverlapMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        createdAt = try container.decode(String.self, forKey: .createdAt)
        eventId = try container.decode(String.self, forKey: .eventId)
        ordering = try container.decodeIfPresent(String.self, forKey: .ordering)
        visibilityModel = try container.decodeIfPresent(String.self, forKey: .visibilityModel)
        if !container.contains(.recommendedOverlapMs) {
            recommendedOverlapMs = nil
        } else if try container.decodeNil(forKey: .recommendedOverlapMs) {
            recommendedOverlapMs = nil
        } else if let signed = try? container.decode(Int64.self, forKey: .recommendedOverlapMs) {
            recommendedOverlapMs = signed
        } else {
            let unsigned = try container.decode(UInt64.self, forKey: .recommendedOverlapMs)
            recommendedOverlapMs = unsigned > UInt64(Int64.max) ? Int64.max : Int64(unsigned)
        }
    }

    /// Computes a safe initial catch-up anchor cursor by subtracting the clamped overlap window
    /// (`[0, 60_000] ms`, defaulting to `2000 ms`) from `createdAt` using exact 64-bit integer
    /// microsecond arithmetic (never using the local device clock and never losing microsecond
    /// precision) and setting `event_id` to the all-zero UUID.
    public func overlapAnchorCursor() -> ScopeSyncCursorPayload? {
        guard !eventId.isEmpty,
              UUID(uuidString: eventId) != nil,
              eventId.lowercased() != Self.zeroEventId else {
            return nil
        }
        if let ordering, ordering != Self.canonicalOrdering {
            return nil
        }
        guard let parsed = ScopeSyncCursorPayload.parseRFC3339Timestamp(createdAt),
              parsed.seconds > 0,
              UInt64(parsed.seconds) <= ScopeSyncCursorPayload.maxValidRFC3339EpochSeconds else {
            return nil
        }
        let totalMicros = parsed.seconds * 1_000_000 + Int64(parsed.nanoseconds / 1_000)
        let clampedOverlapMs = min(max(recommendedOverlapMs ?? Self.defaultOverlapMs, 0), Self.maxOverlapMs)
        let overlapMicros = clampedOverlapMs * 1_000
        let anchoredMicros = max(0, totalMicros - overlapMicros)
        guard let formatted = ScopeSyncCursorPayload.formatRFC3339Micros(totalMicros: anchoredMicros) else {
            return nil
        }
        return ScopeSyncCursorPayload(createdAt: formatted, eventId: Self.zeroEventId)
    }
}

// MARK: - DEC084 Batch External Join Response Payloads (B08)

/// Per-channel result entry in `POST /v1/e2ee/channels/group_info/batch` (`B08`).
public struct BatchGroupInfoItemResult: Decodable, Equatable, Sendable {
    public let cid: String
    /// `"ok"` | `"error"`
    public let status: String
    public let epoch: UInt64?
    public let groupGeneration: UInt64?
    public let groupId: [UInt8]?
    public let groupInfo: [UInt8]?
    public let groupInfoSha256: String?
    public let isStale: Bool?
    public let externalJoinPrerequisite: ExternalJoinPrerequisitePayload?
    public let errorCode: String?
    public let expectedEpoch: UInt64?
    public let message: String?
    public let retryable: Bool?

    public init(
        cid: String,
        status: String,
        epoch: UInt64? = nil,
        groupGeneration: UInt64? = nil,
        groupId: [UInt8]? = nil,
        groupInfo: [UInt8]? = nil,
        groupInfoSha256: String? = nil,
        isStale: Bool? = nil,
        externalJoinPrerequisite: ExternalJoinPrerequisitePayload? = nil,
        errorCode: String? = nil,
        expectedEpoch: UInt64? = nil,
        message: String? = nil,
        retryable: Bool? = nil
    ) {
        self.cid = cid
        self.status = status
        self.epoch = epoch
        self.groupGeneration = groupGeneration
        self.groupId = groupId
        self.groupInfo = groupInfo
        self.groupInfoSha256 = groupInfoSha256
        self.isStale = isStale
        self.externalJoinPrerequisite = externalJoinPrerequisite
        self.errorCode = errorCode
        self.expectedEpoch = expectedEpoch
        self.message = message
        self.retryable = retryable
    }

    public func isValidExternalJoinIdentity(installedGeneration: Int) -> Bool {
        guard status == "ok",
              let epoch,
              let groupGeneration,
              let groupInfo, !groupInfo.isEmpty,
              let installedU64 = UInt64(exactly: max(0, installedGeneration)) else {
            return false
        }
        let maxSafe: UInt64 = 9_007_199_254_740_991
        return groupGeneration >= installedU64
            && groupGeneration <= maxSafe
            && epoch < maxSafe
            && (groupId.map { (1...255).contains($0.count) } ?? (groupGeneration == 0))
    }

    public var authorizesActiveMemberRecovery: Bool {
        isStale != true && externalJoinPrerequisite?.reason == "active_member_recovery"
    }

    enum CodingKeys: String, CodingKey {
        case cid
        case status
        case epoch
        case groupGeneration = "group_generation"
        case groupId = "group_id"
        case groupInfo = "group_info"
        case groupInfoSha256 = "group_info_sha256"
        case isStale = "is_stale"
        case externalJoinPrerequisite = "external_join_prerequisite"
        case errorCode = "error_code"
        case expectedEpoch = "expected_epoch"
        case message
        case retryable
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cid = try container.decode(String.self, forKey: .cid)
        status = try container.decode(String.self, forKey: .status)
        epoch = try container.decodeIfPresent(UInt64.self, forKey: .epoch)
        groupGeneration = try container.decodeIfPresent(UInt64.self, forKey: .groupGeneration)
        groupId = try container.decodeE2eeBytesIfPresent(forKey: .groupId)
        groupInfo = try container.decodeE2eeBytesIfPresent(forKey: .groupInfo)
        groupInfoSha256 = try container.decodeIfPresent(String.self, forKey: .groupInfoSha256)
        isStale = try container.decodeIfPresent(Bool.self, forKey: .isStale)
        externalJoinPrerequisite = try container.decodeIfPresent(
            ExternalJoinPrerequisitePayload.self,
            forKey: .externalJoinPrerequisite
        )
        errorCode = try container.decodeIfPresent(String.self, forKey: .errorCode)
        expectedEpoch = try container.decodeIfPresent(UInt64.self, forKey: .expectedEpoch)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        retryable = try container.decodeIfPresent(Bool.self, forKey: .retryable)
    }
}

/// Paginated response body for `POST /v1/e2ee/channels/group_info/batch` (`B08`).
public struct BatchGetGroupInfoResponseBody: Decodable, Equatable, Sendable {
    public let results: [BatchGroupInfoItemResult]
    public let truncatedByByteBudget: Bool
    public let nextOffset: Int?

    public init(
        results: [BatchGroupInfoItemResult],
        truncatedByByteBudget: Bool = false,
        nextOffset: Int? = nil
    ) {
        self.results = results
        self.truncatedByByteBudget = truncatedByByteBudget
        self.nextOffset = nextOffset
    }

    enum CodingKeys: String, CodingKey {
        case results
        case truncatedByByteBudget = "truncated_by_byte_budget"
        case nextOffset = "next_offset"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        results = try container.decodeIfPresent([BatchGroupInfoItemResult].self, forKey: .results) ?? []
        truncatedByByteBudget = try container.decodeIfPresent(Bool.self, forKey: .truncatedByByteBudget) ?? false
        nextOffset = try container.decodeIfPresent(Int.self, forKey: .nextOffset)
    }
}

/// 14-field canonical rejection receipt returned by Bellboy on `POST /v1/e2ee/channels/batch_external_join`
/// and `POST /v1/e2ee/channels/external_join/receipts/batch` (`B08`).
///
/// Preserves strict key-presence and `event_id == nil` / `acceptance_context == nil` checks so a
/// tampered or partial rejection payload NEVER retires a durable isolated candidate.
struct BatchExternalJoinRejectedReceiptPayload: Decodable, Sendable {
    let version: Int
    let operationId: String
    let cid: String
    let state: String
    let deliveryPending: Bool
    let groupGeneration: UInt64
    let epoch: UInt64
    let groupId: String?
    let commitSha256: String
    let groupInfoSha256: String?
    let eventId: String?
    let acceptanceContext: E2eeArchiveWire?
    let rejectionReason: String
    let rejectedAt: String

    // Explicit wire integrity flags so missing keys or non-null wrong-typed values fail closed
    // without breaking decoding of valid sibling items in the same batch response.
    let hasAllRequiredWireKeys: Bool
    let isEventIdExplicitlyNull: Bool
    let isAcceptanceContextExplicitlyNull: Bool

    enum CodingKeys: String, CodingKey {
        case version
        case operationId = "operation_id"
        case cid
        case state
        case deliveryPending = "delivery_pending"
        case groupGeneration = "group_generation"
        case epoch
        case groupId = "group_id"
        case commitSha256 = "commit_sha256"
        case groupInfoSha256 = "group_info_sha256"
        case eventId = "event_id"
        case acceptanceContext = "acceptance_context"
        case rejectionReason = "rejection_reason"
        case rejectedAt = "rejected_at"
    }

    init(
        version: Int,
        operationId: String,
        cid: String,
        state: String,
        deliveryPending: Bool = false,
        groupGeneration: UInt64,
        epoch: UInt64,
        groupId: String?,
        commitSha256: String,
        groupInfoSha256: String?,
        eventId: String? = nil,
        acceptanceContext: E2eeArchiveWire? = nil,
        rejectionReason: String,
        rejectedAt: String,
        hasAllRequiredWireKeys: Bool = true
    ) {
        self.version = version
        self.operationId = operationId
        self.cid = cid
        self.state = state
        self.deliveryPending = deliveryPending
        self.groupGeneration = groupGeneration
        self.epoch = epoch
        self.groupId = groupId
        self.commitSha256 = commitSha256
        self.groupInfoSha256 = groupInfoSha256
        self.eventId = eventId
        self.acceptanceContext = acceptanceContext
        self.rejectionReason = rejectionReason
        self.rejectedAt = rejectedAt
        self.hasAllRequiredWireKeys = hasAllRequiredWireKeys
        self.isEventIdExplicitlyNull = (eventId == nil)
        if let acceptanceContext {
            if case .null = acceptanceContext {
                self.isAcceptanceContextExplicitlyNull = true
            } else {
                self.isAcceptanceContextExplicitlyNull = false
            }
        } else {
            self.isAcceptanceContextExplicitlyNull = true
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let requiredKeys: [CodingKeys] = [
            .version, .operationId, .cid, .state, .deliveryPending,
            .groupGeneration, .epoch, .groupId, .commitSha256, .groupInfoSha256,
            .eventId, .acceptanceContext, .rejectionReason, .rejectedAt
        ]
        var wireValid = requiredKeys.allSatisfy { container.contains($0) }

        if let v = try? container.decode(Int.self, forKey: .version) {
            version = v
        } else {
            version = -1
            wireValid = false
        }
        if let op = try? container.decode(String.self, forKey: .operationId) {
            operationId = op
        } else {
            operationId = ""
            wireValid = false
        }
        if let c = try? container.decode(String.self, forKey: .cid) {
            cid = c
        } else {
            cid = ""
            wireValid = false
        }
        if let s = try? container.decode(String.self, forKey: .state) {
            state = s
        } else {
            state = ""
            wireValid = false
        }
        if let dp = try? container.decode(Bool.self, forKey: .deliveryPending) {
            deliveryPending = dp
        } else {
            deliveryPending = true
            wireValid = false
        }
        if let gen = try? container.decode(UInt64.self, forKey: .groupGeneration) {
            groupGeneration = gen
        } else {
            groupGeneration = UInt64.max
            wireValid = false
        }
        if let ep = try? container.decode(UInt64.self, forKey: .epoch) {
            epoch = ep
        } else {
            epoch = UInt64.max
            wireValid = false
        }
        if container.contains(.groupId) {
            if (try? container.decodeNil(forKey: .groupId)) == true {
                groupId = nil
            } else if let s = try? container.decode(String.self, forKey: .groupId) {
                groupId = s
            } else {
                groupId = nil
                wireValid = false
            }
        } else {
            groupId = nil
            wireValid = false
        }
        if let cs = try? container.decode(String.self, forKey: .commitSha256) {
            commitSha256 = cs
        } else {
            commitSha256 = ""
            wireValid = false
        }
        if container.contains(.groupInfoSha256) {
            if (try? container.decodeNil(forKey: .groupInfoSha256)) == true {
                groupInfoSha256 = nil
            } else if let s = try? container.decode(String.self, forKey: .groupInfoSha256) {
                groupInfoSha256 = s
            } else {
                groupInfoSha256 = nil
                wireValid = false
            }
        } else {
            groupInfoSha256 = nil
            wireValid = false
        }

        if container.contains(.eventId) {
            if (try? container.decodeNil(forKey: .eventId)) == true {
                eventId = nil
                isEventIdExplicitlyNull = true
            } else if let raw = try? container.decode(E2eeArchiveWire.self, forKey: .eventId) {
                if case .null = raw {
                    eventId = nil
                    isEventIdExplicitlyNull = true
                } else {
                    eventId = raw.string ?? "<non-null>"
                    isEventIdExplicitlyNull = false
                }
            } else {
                eventId = "<invalid>"
                isEventIdExplicitlyNull = false
            }
        } else {
            eventId = nil
            isEventIdExplicitlyNull = false
        }

        if container.contains(.acceptanceContext) {
            if (try? container.decodeNil(forKey: .acceptanceContext)) == true {
                acceptanceContext = nil
                isAcceptanceContextExplicitlyNull = true
            } else if let raw = try? container.decode(E2eeArchiveWire.self, forKey: .acceptanceContext) {
                if case .null = raw {
                    acceptanceContext = nil
                    isAcceptanceContextExplicitlyNull = true
                } else {
                    acceptanceContext = raw
                    isAcceptanceContextExplicitlyNull = false
                }
            } else {
                acceptanceContext = .string("<invalid>")
                isAcceptanceContextExplicitlyNull = false
            }
        } else {
            acceptanceContext = nil
            isAcceptanceContextExplicitlyNull = false
        }

        if let rr = try? container.decode(String.self, forKey: .rejectionReason) {
            rejectionReason = rr
        } else {
            rejectionReason = ""
            wireValid = false
        }
        if let ra = try? container.decode(String.self, forKey: .rejectedAt) {
            rejectedAt = ra
        } else {
            rejectedAt = ""
            wireValid = false
        }
        hasAllRequiredWireKeys = wireValid
    }
}

/// Per-item outcome returned by `POST /v1/e2ee/channels/batch_external_join` (`B08`).
struct BatchExternalJoinItemResult: Decodable, Sendable {
    let cid: String
    let operationId: String?
    /// `"accepted"` | `"error"`
    let status: String
    let externalJoinReceipt: InlineExternalJoinReceiptPayload?
    let acceptanceCursor: ExternalJoinAcceptanceCursorPayload?
    let rejectedReceipt: BatchExternalJoinRejectedReceiptPayload?
    let errorCode: String?
    let expectedEpoch: UInt64?
    /// Optional cooldown retry delay returned on `error_code == "resync_cooldown_exceeded"` (`B09`).
    let retryAfterSeconds: UInt64?
    let message: String?
    let retryable: Bool?

    enum CodingKeys: String, CodingKey {
        case cid
        case operationId = "operation_id"
        case status
        case externalJoinReceipt = "external_join_receipt"
        case acceptanceCursor = "acceptance_cursor"
        case rejectedReceipt = "rejected_receipt"
        case errorCode = "error_code"
        case expectedEpoch = "expected_epoch"
        case retryAfterSeconds = "retry_after_seconds"
        case message
        case retryable
    }

    init(
        cid: String,
        operationId: String? = nil,
        status: String,
        externalJoinReceipt: InlineExternalJoinReceiptPayload? = nil,
        acceptanceCursor: ExternalJoinAcceptanceCursorPayload? = nil,
        rejectedReceipt: BatchExternalJoinRejectedReceiptPayload? = nil,
        errorCode: String? = nil,
        expectedEpoch: UInt64? = nil,
        retryAfterSeconds: UInt64? = nil,
        message: String? = nil,
        retryable: Bool? = nil
    ) {
        self.cid = cid
        self.operationId = operationId
        self.status = status
        self.externalJoinReceipt = externalJoinReceipt
        self.acceptanceCursor = acceptanceCursor
        self.rejectedReceipt = rejectedReceipt
        self.errorCode = errorCode
        self.expectedEpoch = expectedEpoch
        self.retryAfterSeconds = retryAfterSeconds
        self.message = message
        self.retryable = retryable
    }
}

/// Response body for `POST /v1/e2ee/channels/batch_external_join` (`B08`).
struct BatchExternalJoinResponseBody: Decodable, Sendable {
    let results: [BatchExternalJoinItemResult]

    init(results: [BatchExternalJoinItemResult]) {
        self.results = results
    }

    enum CodingKeys: String, CodingKey {
        case results
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        results = try container.decodeIfPresent([BatchExternalJoinItemResult].self, forKey: .results) ?? []
    }
}

/// Per-item receipt reconciliation outcome returned by `POST /v1/e2ee/channels/external_join/receipts/batch` (`B08`).
struct BatchExternalJoinReceiptItemResult: Decodable, Sendable {
    let cid: String
    let operationId: String
    /// `"accepted"` | `"rejected"` | `"not_found"` | `"error"`
    let status: String
    let deliveryPending: Bool?
    let externalJoinReceipt: InlineExternalJoinReceiptPayload?
    let acceptanceCursor: ExternalJoinAcceptanceCursorPayload?
    let rejectedReceipt: BatchExternalJoinRejectedReceiptPayload?
    let rejectionReason: String?
    let rejectedAt: String?
    let errorCode: String?
    let message: String?
    let retryable: Bool?

    enum CodingKeys: String, CodingKey {
        case cid
        case operationId = "operation_id"
        case status
        case deliveryPending = "delivery_pending"
        case externalJoinReceipt = "external_join_receipt"
        case acceptanceCursor = "acceptance_cursor"
        case rejectedReceipt = "rejected_receipt"
        case rejectionReason = "rejection_reason"
        case rejectedAt = "rejected_at"
        case errorCode = "error_code"
        case message
        case retryable
    }

    init(
        cid: String,
        operationId: String,
        status: String,
        deliveryPending: Bool? = nil,
        externalJoinReceipt: InlineExternalJoinReceiptPayload? = nil,
        acceptanceCursor: ExternalJoinAcceptanceCursorPayload? = nil,
        rejectedReceipt: BatchExternalJoinRejectedReceiptPayload? = nil,
        rejectionReason: String? = nil,
        rejectedAt: String? = nil,
        errorCode: String? = nil,
        message: String? = nil,
        retryable: Bool? = nil
    ) {
        self.cid = cid
        self.operationId = operationId
        self.status = status
        self.deliveryPending = deliveryPending
        self.externalJoinReceipt = externalJoinReceipt
        self.acceptanceCursor = acceptanceCursor
        self.rejectedReceipt = rejectedReceipt
        self.rejectionReason = rejectionReason
        self.rejectedAt = rejectedAt
        self.errorCode = errorCode
        self.message = message
        self.retryable = retryable
    }
}

/// Paginated response body for `POST /v1/e2ee/channels/external_join/receipts/batch` (`B08`).
struct BatchExternalJoinReceiptsResponseBody: Decodable, Sendable {
    let results: [BatchExternalJoinReceiptItemResult]
    let truncatedByByteBudget: Bool
    let nextOffset: Int?

    init(
        results: [BatchExternalJoinReceiptItemResult],
        truncatedByByteBudget: Bool = false,
        nextOffset: Int? = nil
    ) {
        self.results = results
        self.truncatedByByteBudget = truncatedByByteBudget
        self.nextOffset = nextOffset
    }

    enum CodingKeys: String, CodingKey {
        case results
        case truncatedByByteBudget = "truncated_by_byte_budget"
        case nextOffset = "next_offset"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        results = try container.decodeIfPresent([BatchExternalJoinReceiptItemResult].self, forKey: .results) ?? []
        truncatedByByteBudget = try container.decodeIfPresent(Bool.self, forKey: .truncatedByByteBudget) ?? false
        nextOffset = try container.decodeIfPresent(Int.self, forKey: .nextOffset)
    }
}

/// Top-level response for POST /v1/e2ee/scope_sync.
///
/// Scope sync nests the per-scope results under a `channels` map (keyed by raw scope CID
/// string, e.g. "team:ch001") and returns the user-scoped cleanup stream — channels the
/// current user was removed from, or that were deleted for everyone — under
/// `removed_channels`.
struct E2eSyncPayload: Decodable {
    /// Per-scope results, keyed by raw scope CID string.
    let channels: [String: E2eSyncChannelPayload]
    /// User-scoped removal stream — delete local group + cached messages for each cid.
    let removedChannels: RemovedChannelsPayload?

    enum CodingKeys: String, CodingKey {
        case channels
        case removedChannels = "removed_channels"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        channels = try container.decodeIfPresent([String: E2eSyncChannelPayload].self, forKey: .channels) ?? [:]
        removedChannels = try container.decodeIfPresent(RemovedChannelsPayload.self, forKey: .removedChannels)
    }
}

/// The `removed_channels` stream returned by sync: channels the current user was removed
/// from (self-leave, kicked, invite rejected) or that were deleted for everyone. For each
/// entry the client deletes the local MLS group + cached messages for `cid`, then advances
/// the removal cursor to `nextCursor`.
struct RemovedChannelsPayload: Decodable {
    let events: [RemovedChannelEventPayload]
    let hasMore: Bool
    let nextCursor: RemovedSyncCursorPayload?

    enum CodingKeys: String, CodingKey {
        case events
        case hasMore = "has_more"
        case nextCursor = "next_cursor"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        events = try container.decodeIfPresent([RemovedChannelEventPayload].self, forKey: .events) ?? []
        hasMore = try container.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        nextCursor = try container.decodeIfPresent(RemovedSyncCursorPayload.self, forKey: .nextCursor)
    }
}

/// A single entry in the `removed_channels` stream (one row from `member_removal_history`).
struct RemovedChannelEventPayload: Decodable {
    /// The channel the current user was removed from / that was deleted.
    let cid: String
    let eventId: String?
    let channelId: String?
    let channelType: String?
    /// Parent cid for a removed topic; may be null.
    let parentCid: String?
    let removedAt: String?
    let removedBy: String?
    /// One of: `self_remove`, `kicked`, `invite_rejected`, `channel_deleted`.
    let removalType: String?
    let reason: String?
    let selfRemove: Bool?

    enum CodingKeys: String, CodingKey {
        case cid
        case eventId = "event_id"
        case channelId = "channel_id"
        case channelType = "channel_type"
        case parentCid = "parent_cid"
        case removedAt = "removed_at"
        case removedBy = "removed_by"
        case removalType = "removal_type"
        case reason
        case selfRemove = "self_remove"
    }
}

/// Cursor for the `removed_channels` stream: `{removed_at, event_id}` with an RFC3339
/// `removed_at`. Kept as a string end-to-end so sub-millisecond precision is not lost.
public struct RemovedSyncCursorPayload: Codable, Equatable {
    public let removedAt: String
    public let eventId: String

    public init(removedAt: String, eventId: String) {
        self.removedAt = removedAt
        self.eventId = eventId
    }

    enum CodingKeys: String, CodingKey {
        case removedAt = "removed_at"
        case eventId = "event_id"
    }
}

/// Events and pagination info for a single scope returned by /v1/e2ee/scope_sync.
struct E2eSyncChannelPayload: Decodable {
    /// Ordered list of protocol, application, and metadata events for this scope.
    let events: [E2eSyncEventEnvelope]
    /// `true` when more events are available; resend with `nextCursor` to fetch the rest.
    let hasMore: Bool
    /// Composite cursor to resend on the next sync for this scope. Echo it back verbatim.
    /// Present when the scope returned events; may be absent for an empty scope result.
    let nextCursor: ScopeSyncCursorPayload?
    /// Explicit server attestation that an empty `has_more` page came from bounded filtered
    /// scanning and did not encounter an unmaterialized fresh payload, so `nextCursor` is safe
    /// to persist and advance. Older servers omit this field (decoded as `false`, fail-closed).
    let filteredCursorSafe: Bool

    enum CodingKeys: String, CodingKey {
        case events
        case hasMore = "has_more"
        case nextCursor = "next_cursor"
        case filteredCursorSafe = "filtered_cursor_safe"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        events = try container.decodeIfPresent([E2eSyncEventEnvelope].self, forKey: .events) ?? []
        hasMore = try container.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        nextCursor = try container.decodeIfPresent(ScopeSyncCursorPayload.self, forKey: .nextCursor)
        filteredCursorSafe = try container.decodeIfPresent(Bool.self, forKey: .filteredCursorSafe) ?? false
    }
}

/// Durable identity and raw bytes for one scope-sync event.
///
/// The typed event remains convenient for application code, while the raw envelope is what the
/// durable inbox persists for idempotent replay after process death.
struct E2eSyncEventEnvelope: Decodable {
    let eventId: String
    let createdAt: Date
    let createdAtRaw: String
    let rawEnvelope: Data
    let event: E2eSyncEventPayload

    private enum CodingKeys: String, CodingKey {
        case eventId = "event_id"
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        eventId = try container.decode(String.self, forKey: .eventId)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        createdAtRaw = try container.decode(String.self, forKey: .createdAt)
        let rawEncoder = JSONEncoder()
        rawEncoder.outputFormatting = [.sortedKeys]
        let rawData = try rawEncoder.encode(RawJSON(from: decoder))
        // Typed field decoders already count a legacy wire representation. Canonicalizing this
        // second copy is for durable deduplication only and must not double-count the same event.
        rawEnvelope = try E2eeWireJSONCanonicalizer.canonicalizeJSONData(
            rawData,
            recordLegacyUsage: false
        )
        event = try E2eSyncEventPayload(from: decoder)
    }
}

extension E2eSyncEventEnvelope {
    /// Preserve the server identity and protocol bytes in the same shape as scope_sync.
    /// This conversion neither invents an event ID nor acknowledges offline delivery.
    static func realtimeProtocol(from raw: RawJSON) throws -> E2eSyncEventEnvelope? {
        guard case .dictionary(let root) = raw,
              case .dictionary(var data) = root["protocol_data"],
              let id = root["event_id"]?.stringValue, UUID(uuidString: id) != nil,
              let createdAt = root["created_at"] else { return nil }
        data["event_id"] = .string(id)
        data["created_at"] = createdAt
        data["acceptance_context"] = root["acceptance_context"]
        var envelope: [String: RawJSON] = ["type": .string("protocol"), "event_id": .string(id),
            "created_at": createdAt, "data": .dictionary(data)]
        envelope["cid"] = root["cid"]
        envelope["parent_cid"] = root["parent_cid"]
        return try JSONDecoder.default.decode(Self.self, from: JSONEncoder().encode(RawJSON.dictionary(envelope)))
    }

    /// Bellboy's `/scope_sync` canonical ordering is
    /// `(created_at, protocol/application/metadata rank, event_id)`.
    ///
    /// The rank must survive a process restart. Sorting durable rows by timestamp and UUID only
    /// can move an application message in front of the commit at the same timestamp, leaving the
    /// local group on the wrong epoch and permanently blocking the scope.
    var scopeSyncKindRank: Int {
        switch event {
        case .protocol:
            return 0
        case .application:
            return 1
        default:
            return 2
        }
    }

    static func canonicalScopeSyncOrder(
        _ lhs: E2eSyncEventEnvelope,
        _ rhs: E2eSyncEventEnvelope
    ) -> Bool {
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt < rhs.createdAt
        }
        if lhs.scopeSyncKindRank != rhs.scopeSyncKindRank {
            return lhs.scopeSyncKindRank < rhs.scopeSyncKindRank
        }
        // UUID's canonical textual order is equivalent to its raw 16-byte order. Normalize case
        // so a non-canonical producer cannot make replay ordering platform-dependent.
        return lhs.eventId.lowercased() < rhs.eventId.lowercased()
    }
}

/// A single event entry inside a channel's sync result.
enum E2eSyncEventPayload: Decodable {
    /// An MLS protocol message (commit, welcome, proposal, external_commit).
    case `protocol`(E2eSyncProtocolData)
    /// An encrypted application message.
    case application(E2eSyncApplicationData)
    /// A reaction event (reaction.new, reaction.updated, reaction.deleted).
    /// Overwrites the reaction snapshot for the referenced message.
    case reaction(ReactionSyncData)
    /// A message deletion event. Removes the local message/cache entry.
    case messageDeleted(MessageDeletedSyncData)
    /// A message update event. The latest edited snapshot should be decrypted and upserted.
    case messageUpdated(MessageUpdatedSyncData)
    /// A message pin/unpin event. Patches the pin state on the message.
    case messagePin(MessagePinSyncData)
    /// A member removal event.
    /// `selfRemove == true` → queue pending ghost for composite cleanup.
    /// `selfRemove == false` → treat as admin kick.
    /// The `Date` is the envelope-level `created_at` (not inside the data payload).
    case memberRemoved(MemberRemovedSyncData, Date)
    /// An invite accepted event. Triggers E2E channel sync when MLS is enabled.
    case inviteAccepted(InviteRespondSyncData, Date)
    /// An invite rejected event. Triggers E2E channel sync when MLS is enabled.
    case inviteRejected(InviteRespondSyncData, Date)
    /// A messaging invite rejected event.
    case inviteMessagingRejected(InviteRespondSyncData, Date)
    /// A messaging invite skipped event. Triggers E2E channel sync when MLS is enabled.
    case inviteMessagingSkipped(InviteRespondSyncData, Date)
    /// A websocket event (message.new, member.added, etc.).
    case websocketEvent(EventPayload)
    /// An unknown or undecodable event type. Stored for logging/debugging purposes.
    /// Contains the type string and the raw JSON string of the `data` field.
    case unknown(type: String, rawData: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case data
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let typeString = try container.decode(String.self, forKey: .type)

        do {
            switch typeString {
            case "protocol":
                self = .protocol(try container.decode(E2eSyncProtocolData.self, forKey: .data))
            case "application":
                self = .application(try container.decode(E2eSyncApplicationData.self, forKey: .data))
            case "reaction":
                self = .reaction(try container.decode(ReactionSyncData.self, forKey: .data))
            case "message_deleted":
                self = .messageDeleted(try container.decode(MessageDeletedSyncData.self, forKey: .data))
            case "message_updated":
                self = .messageUpdated(try container.decode(MessageUpdatedSyncData.self, forKey: .data))
            case "message_pin":
                self = .messagePin(try container.decode(MessagePinSyncData.self, forKey: .data))
            case "member_removed":
                let data = try container.decode(MemberRemovedSyncData.self, forKey: .data)
                let envelopeCreatedAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
                self = .memberRemoved(data, envelopeCreatedAt)
            case "invite_accepted":
                let data = try container.decode(InviteRespondSyncData.self, forKey: .data)
                let envelopeCreatedAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
                self = .inviteAccepted(data, envelopeCreatedAt)
            case "invite_rejected":
                let data = try container.decode(InviteRespondSyncData.self, forKey: .data)
                let envelopeCreatedAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
                self = .inviteRejected(data, envelopeCreatedAt)
            case "invite_messaging_rejected":
                let data = try container.decode(InviteRespondSyncData.self, forKey: .data)
                let envelopeCreatedAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
                self = .inviteMessagingRejected(data, envelopeCreatedAt)
            case "invite_messaging_skipped":
                let data = try container.decode(InviteRespondSyncData.self, forKey: .data)
                let envelopeCreatedAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
                self = .inviteMessagingSkipped(data, envelopeCreatedAt)
            default:
                let rawData = Self.extractRawDataString(from: container)
                self = .unknown(type: typeString, rawData: rawData)
            }
        } catch {
            // If decoding a known type's data fails, fall back to unknown so the
            // rest of the event array can still be decoded.
            let rawData = Self.extractRawDataString(from: container)
            self = .unknown(type: typeString, rawData: rawData)
        }
    }

    /// Attempts to extract the raw JSON string of the `data` field for logging.
    private static func extractRawDataString(from container: KeyedDecodingContainer<CodingKeys>) -> String {
        if let rawJSON = try? container.decode(RawJSON.self, forKey: .data) {
            return String(describing: rawJSON)
        }
        return "<unable to read raw data>"
    }

    /// The `created_at` timestamp of the underlying event, used for cursor advancement.
    var createdAt: Date {
        switch self {
        case .protocol(let data): return data.createdAt
        case .application(let data): return data.createdAt
        case .reaction(let data): return data.createdAt
        case .messageDeleted(let data): return data.createdAt
        case .messageUpdated(let data): return data.createdAt
        case .messagePin(let data): return data.createdAt
        case .memberRemoved(_, let createdAt): return createdAt
        case .inviteAccepted(_, let createdAt): return createdAt
        case .inviteRejected(_, let createdAt): return createdAt
        case .inviteMessagingRejected(_, let createdAt): return createdAt
        case .inviteMessagingSkipped(_, let createdAt): return createdAt
        case .websocketEvent(let data): return data.createdAt ?? Date()
        case .unknown: return Date()
        }
    }
}

/// The `data` payload for a `protocol` sync event.
struct E2eSyncProtocolData: Decodable {
    let epoch: Int
    let groupGeneration: Int
    let groupId: [UInt8]?
    let user: UserPayload
    let type: MLSProtocolType
    let commit: [UInt8]?
    let welcome: [UInt8]?
    let ratchetTree: [UInt8]?
    let proposal: [UInt8]?
    let deviceId: String?
    let targetUserIds: [String]?
    let targetDeviceIds: [String]?
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case epoch
        case groupGeneration = "group_generation"
        case groupId = "group_id"
        case user
        case type
        case commit
        case welcome
        case ratchetTree = "ratchet_tree"
        case proposal
        case deviceId = "device_id"
        case targetUserIds = "target_user_ids"
        case targetDeviceIds = "target_device_ids"
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        epoch = try container.decode(Int.self, forKey: .epoch)
        groupGeneration = try container.decodeIfPresent(Int.self, forKey: .groupGeneration) ?? 0
        groupId = try container.decodeE2eeBytesIfPresent(forKey: .groupId)
        user = try container.decode(UserPayload.self, forKey: .user)
        type = try container.decode(MLSProtocolType.self, forKey: .type)
        commit = try container.decodeE2eeBytesIfPresent(forKey: .commit)
        welcome = try container.decodeE2eeBytesIfPresent(forKey: .welcome)
        ratchetTree = try container.decodeE2eeBytesIfPresent(forKey: .ratchetTree)
        proposal = try container.decodeE2eeBytesIfPresent(forKey: .proposal)
        deviceId = try container.decodeIfPresent(String.self, forKey: .deviceId)
        targetUserIds = try container.decodeIfPresent([String].self, forKey: .targetUserIds)
        targetDeviceIds = try container.decodeIfPresent([String].self, forKey: .targetDeviceIds)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
    }
}

/// The `data` payload for an `application` sync event.
struct E2eSyncApplicationData: Decodable {
    let id: String
    let cid: String?
    let user: UserPayload?
    /// Bellboy message type. Keep the raw value so newly introduced or currently unsupported
    /// application variants (for example `poll`) remain decodable during a mixed-client window.
    /// Only `system` changes sync behavior; every other value follows the encrypted application
    /// path and can fail as an application repair without blocking the MLS protocol scope.
    let type: String
    /// Plain-text content; populated for system messages, empty for E2EE messages.
    let text: String?
    /// TLS-serialized MLS ciphertext bytes. Present only for regular (encrypted) messages.
    let mlsCiphertext: [UInt8]?
    let mlsEpoch: Int64?
    let groupGeneration: Int
    let canonicalMessageSequence: UInt64?
    let contentType: String
    let createdAt: Date
    let updatedAt: Date?
    let forwardCid: String?
    let forwardMessageId: String?
    let forwardParentCid: String?
    let e2eeAttachmentIds: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case cid
        case user
        case type
        case text
        case mlsCiphertext = "mls_ciphertext"
        case mlsEpoch = "mls_epoch"
        case groupGeneration = "group_generation"
        case canonicalMessageSequence = "msg_seq"
        case contentType = "content_type"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case forwardCid = "forward_cid"
        case forwardMessageId = "forward_message_id"
        case forwardParentCid = "forward_parent_cid"
        case e2eeAttachmentIds = "e2ee_attachment_ids"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        cid = try container.decodeIfPresent(String.self, forKey: .cid)
        user = try container.decodeIfPresent(UserPayload.self, forKey: .user)
        type = try container.decodeIfPresent(String.self, forKey: .type) ?? MessageType.regular.rawValue
        text = try container.decodeIfPresent(String.self, forKey: .text)
        mlsCiphertext = try container.decodeE2eeBytesIfPresent(forKey: .mlsCiphertext)
        mlsEpoch = try container.decodeIfPresent(Int64.self, forKey: .mlsEpoch)
        groupGeneration = try container.decodeIfPresent(Int.self, forKey: .groupGeneration) ?? 0
        canonicalMessageSequence = try container.decodeIfPresent(UInt64.self, forKey: .canonicalMessageSequence)
        contentType = try container.decode(String.self, forKey: .contentType)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
        forwardCid = try container.decodeIfPresent(String.self, forKey: .forwardCid)
        forwardMessageId = try container.decodeIfPresent(String.self, forKey: .forwardMessageId)
        forwardParentCid = try container.decodeIfPresent(String.self, forKey: .forwardParentCid)
        e2eeAttachmentIds = try container.decodeIfPresent([String].self, forKey: .e2eeAttachmentIds) ?? []
    }

    /// Whether this is a system message rather than an encrypted application message.
    var isSystemMessage: Bool {
        type == MessageType.system.rawValue
    }


    var e2eeReceivedEnvelope: E2eeReceivedMessageEnvelope {
        .init(
            forwardCid: forwardCid,
            forwardMessageId: forwardMessageId,
            forwardParentCid: forwardParentCid,
            attachmentIds: e2eeAttachmentIds
        )
    }
}

/// Top-level response for GET /v1/e2ee/channels/{type}/{id}/sync.
/// Contains time-sorted, merged protocol and application events for a single channel.
struct E2eChannelSyncPayload: Decodable {
    /// Ordered list of protocol and application events for this channel.
    let events: [E2eSyncEventEnvelope]
    /// `true` when more events are available; advance the `since` cursor and repeat the request.
    let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case events
        case hasMore = "has_more"
    }
}

// MARK: - Sync Data Payloads for E2eSyncEventPayload

/// The `data` payload for a `reaction` sync event.
/// Overwrites the reaction snapshot for the given message.
struct ReactionSyncData: Decodable {
    let cid: ChannelId
    let message: MessagePayload
    let reaction: MessageReactionPayload
    let user: UserPayload
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case cid
        case message
        case reaction
        case user
        case createdAt = "created_at"
    }
}

/// The `data` payload for a `message_deleted` sync event.
/// Signals that a message should be removed from local cache.
struct MessageDeletedSyncData: Decodable {
    let cid: ChannelId
    let message: MessagePayload
    let user: UserPayload?
    let hardDelete: Bool
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case cid
        case message
        case user
        case hardDelete = "hard_delete"
        case createdAt = "created_at"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cid = try container.decode(ChannelId.self, forKey: .cid)
        message = try container.decode(MessagePayload.self, forKey: .message)
        user = try container.decodeIfPresent(UserPayload.self, forKey: .user)
        hardDelete = try container.decodeIfPresent(Bool.self, forKey: .hardDelete) ?? true
        createdAt = try container.decode(Date.self, forKey: .createdAt)
    }
}

/// The `data` payload for a `message_updated` sync event.
/// Contains the latest edited snapshot that should be decrypted and upserted.
struct MessageUpdatedSyncData: Decodable {
    // Canonical Bellboy keeps CID on the outer scope envelope. Retain the old nested alias.
    let cid: ChannelId?
    let message: MessagePayload
    let user: UserPayload
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case cid, message, user, sender
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cid = try c.decodeIfPresent(ChannelId.self, forKey: .cid)
        message = try c.decode(MessagePayload.self, forKey: .message)
        user = try c.decodeIfPresent(UserPayload.self, forKey: .sender) ?? c.decode(UserPayload.self, forKey: .user)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
    }
}

/// The `data` payload for a `message_pin` sync event.
/// Patches the pin/unpin state on the message.
struct MessagePinSyncData: Decodable {
    let action: String
    let message: MessagePayload
    let sender: UserPayload?
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case action
        case message
        case sender
        case user
        case createdAt = "created_at"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Bellboy deliberately keeps the CID on the outer scope envelope. `user` was emitted
        // by an older iOS durable row, so retain it as a read-only compatibility alias.
        action = try container.decode(String.self, forKey: .action)
        message = try container.decode(MessagePayload.self, forKey: .message)
        sender = try container.decodeIfPresent(UserPayload.self, forKey: .sender)
            ?? (try container.decodeIfPresent(UserPayload.self, forKey: .user))
        createdAt = try container.decode(Date.self, forKey: .createdAt)
    }
}

/// The `data` payload for a `member_removed` sync event.
/// If `selfRemove` is true, the member left voluntarily — queue a pending ghost for composite cleanup.
/// If `selfRemove` is false, the member was kicked by an admin.
struct MemberRemovedSyncData: Decodable {
    let memberContainer: MemberContainerPayload
    let selfRemove: Bool

    enum CodingKeys: String, CodingKey {
        case memberContainer = "member"
        case selfRemove = "self_remove"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        memberContainer = try container.decode(MemberContainerPayload.self, forKey: .memberContainer)
        selfRemove = try container.decodeIfPresent(Bool.self, forKey: .selfRemove) ?? false
    }
}

/// The `data` payload for invite respond-back sync events
/// (`invite_accepted`, `invite_rejected`, `invite_messaging_rejected`, `invite_messaging_skipped`).
/// All four types share the same shape; the type string determines the respond-back semantics.
struct InviteRespondSyncData: Decodable {
    let mlsEnabled: Bool
    let memberContainer: MemberContainerPayload
    let topicCids: [ChannelId]?

    enum CodingKeys: String, CodingKey {
        case mlsEnabled = "mls_enabled"
        case memberContainer = "member"
        case topicCids = "topic_cids"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mlsEnabled = try container.decodeIfPresent(Bool.self, forKey: .mlsEnabled) ?? false
        memberContainer = try container.decode(MemberContainerPayload.self, forKey: .memberContainer)
        topicCids = try container.decodeIfPresent([ChannelId].self, forKey: .topicCids)
    }
}

public struct MlsSyncPayload: Decodable {

}


public enum MLSProtocolType: String, Decodable {
    case commit
    case externalCommit = "external_commit"
    case welcome
    case proposal
}

public struct MLSProtocolMessagePayload: Decodable {
    let type: MLSProtocolType
    let epoch: Int
    let groupGeneration: Int
    let groupId: [UInt8]?
    let user: UserPayload
    let deviceId: String?
    let commit: [UInt8]?
    let welcome: [UInt8]?
    let ratchetTree: [UInt8]?
    let targetUserIds: [String]?
    let targetDeviceIds: [String]?
    let proposal: [UInt8]?

    var processData: Data? {
        switch type {
        case .commit, .externalCommit:
            return commit != nil ? Data(commit!) : nil
        case .welcome:
            return welcome != nil ? Data(welcome!) : nil
        case .proposal:
            return proposal != nil ? Data(proposal!) : nil
        default:
            return nil
        }
    }

    enum CodingKeys: String, CodingKey {
        case type
        case epoch
        case groupGeneration = "group_generation"
        case groupId = "group_id"
        case user
        case deviceId = "device_id"
        case commit
        case welcome
        case ratchetTree = "ratchet_tree"
        case targetUserIds = "target_user_ids"
        case targetDeviceIds = "target_device_ids"
        case proposal
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(MLSProtocolType.self, forKey: .type)
        epoch = try container.decode(Int.self, forKey: .epoch)
        groupGeneration = try container.decodeIfPresent(Int.self, forKey: .groupGeneration) ?? 0
        groupId = try container.decodeE2eeBytesIfPresent(forKey: .groupId)
        user = try container.decode(UserPayload.self, forKey: .user)
        deviceId = try container.decodeIfPresent(String.self, forKey: .deviceId)
        commit = try container.decodeE2eeBytesIfPresent(forKey: .commit)
        welcome = try container.decodeE2eeBytesIfPresent(forKey: .welcome)
        ratchetTree = try container.decodeE2eeBytesIfPresent(forKey: .ratchetTree)
        targetUserIds = try container.decodeIfPresent([String].self, forKey: .targetUserIds)
        targetDeviceIds = try container.decodeIfPresent([String].self, forKey: .targetDeviceIds)
        proposal = try container.decodeE2eeBytesIfPresent(forKey: .proposal)
    }
}
