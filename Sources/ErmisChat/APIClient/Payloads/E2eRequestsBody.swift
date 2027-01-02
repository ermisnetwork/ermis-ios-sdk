//
// Copyright 2025 Ermis Inc.
//

import Foundation

struct E2eeMlsRolloutTelemetryRequestBody: Encodable {
    let platform = "ios"
    let observations: [E2eeMlsRolloutMetricObservation]
}

/// Request body for uploading GroupInfo after a successful MLS commit.
public struct UploadGroupInfoRequestBody: Encodable {
    /// TLS-serialized GroupInfo bytes.
    public let groupInfo: [UInt8]
    /// New epoch after the commit.
    public let epoch: Int
    public let expected: GiPublicationTarget?
    public let observedHash: String?
    public let requestId: String?
    public let leaseToken: String?

    public init(groupInfo: Data, epoch: Int, requestId: String? = nil, leaseToken: String? = nil, expected: GiPublicationTarget? = nil, observedHash: String? = nil) {
        self.groupInfo = groupInfo.uint8Array
        self.epoch = epoch
        self.expected = expected
        self.observedHash = observedHash
        self.requestId = requestId
        self.leaseToken = leaseToken
    }

    enum CodingKeys: String, CodingKey {
        case groupInfo = "group_info"
        case epoch
        case expected
        case observedHash = "observed_hash"
        case requestId = "request_id"
        case leaseToken = "lease_token"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeE2eeBytes(groupInfo, forKey: .groupInfo)
        try container.encode(epoch, forKey: .epoch)
        try container.encodeIfPresent(expected, forKey: .expected)
        try container.encodeIfPresent(observedHash, forKey: .observedHash)
        try container.encodeIfPresent(requestId, forKey: .requestId)
        try container.encodeIfPresent(leaseToken, forKey: .leaseToken)
    }
}

struct ClaimGroupInfoRefreshRequestBody: Encodable {
    let requestId: String

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
    }
}

struct ReportGroupInfoFailureRequestBody: Encodable {
    let reason: String
    let observedEpoch: Int
    let observedHash: String

    enum CodingKeys: String, CodingKey {
        case reason
        case observedEpoch = "observed_epoch"
        case observedHash = "observed_hash"
    }
}

struct ClaimMlsRebootstrapRequestBody: Encodable, Equatable {
    let operationKey: String
    let expectedGeneration: Int
    let expectedEpoch: Int
    let protocolVersion: Int

    enum CodingKeys: String, CodingKey {
        case operationKey = "operation_key"
        case expectedGeneration = "expected_generation"
        case expectedEpoch = "expected_epoch"
        case protocolVersion = "protocol_version"
    }
}

struct MlsRebootstrapRecipientBody: Codable, Equatable {
    let userId: String
    let deviceId: String
    let keyPackageId: String

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case deviceId = "device_id"
        case keyPackageId = "key_package_id"
    }
}

struct CompleteMlsRebootstrapRequestBody: Codable, Equatable {
    let operationId: String
    let operationKey: String
    let leaseToken: String
    let expectedGeneration: Int
    let expectedEpoch: Int
    let newGeneration: Int
    let newEpoch: Int
    let membershipVersion: String
    let groupId: [UInt8]
    let groupInfo: [UInt8]
    let ratchetTree: [UInt8]
    let welcome: [UInt8]?
    let recipients: [MlsRebootstrapRecipientBody]

    enum CodingKeys: String, CodingKey {
        case operationId = "operation_id"
        case operationKey = "operation_key"
        case leaseToken = "lease_token"
        case expectedGeneration = "expected_generation"
        case expectedEpoch = "expected_epoch"
        case newGeneration = "new_generation"
        case newEpoch = "new_epoch"
        case membershipVersion = "membership_version"
        case groupId = "group_id"
        case groupInfo = "group_info"
        case ratchetTree = "ratchet_tree"
        case welcome
        case recipients
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(operationId, forKey: .operationId)
        try container.encode(operationKey, forKey: .operationKey)
        try container.encode(leaseToken, forKey: .leaseToken)
        try container.encode(expectedGeneration, forKey: .expectedGeneration)
        try container.encode(expectedEpoch, forKey: .expectedEpoch)
        try container.encode(newGeneration, forKey: .newGeneration)
        try container.encode(newEpoch, forKey: .newEpoch)
        try container.encode(membershipVersion, forKey: .membershipVersion)
        try container.encodeE2eeBytes(groupId, forKey: .groupId)
        try container.encodeE2eeBytes(groupInfo, forKey: .groupInfo)
        try container.encodeE2eeBytes(ratchetTree, forKey: .ratchetTree)
        if let welcome {
            try container.encodeE2eeBytes(welcome, forKey: .welcome)
        }
        try container.encode(recipients, forKey: .recipients)
    }

    init(
        operationId: String,
        operationKey: String,
        leaseToken: String,
        expectedGeneration: Int,
        expectedEpoch: Int,
        newGeneration: Int,
        newEpoch: Int,
        membershipVersion: String,
        groupId: [UInt8],
        groupInfo: [UInt8],
        ratchetTree: [UInt8],
        welcome: [UInt8]?,
        recipients: [MlsRebootstrapRecipientBody]
    ) {
        self.operationId = operationId
        self.operationKey = operationKey
        self.leaseToken = leaseToken
        self.expectedGeneration = expectedGeneration
        self.expectedEpoch = expectedEpoch
        self.newGeneration = newGeneration
        self.newEpoch = newEpoch
        self.membershipVersion = membershipVersion
        self.groupId = groupId
        self.groupInfo = groupInfo
        self.ratchetTree = ratchetTree
        self.welcome = welcome
        self.recipients = recipients
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        operationId = try container.decode(String.self, forKey: .operationId)
        operationKey = try container.decode(String.self, forKey: .operationKey)
        leaseToken = try container.decode(String.self, forKey: .leaseToken)
        expectedGeneration = try container.decode(Int.self, forKey: .expectedGeneration)
        expectedEpoch = try container.decode(Int.self, forKey: .expectedEpoch)
        newGeneration = try container.decode(Int.self, forKey: .newGeneration)
        newEpoch = try container.decode(Int.self, forKey: .newEpoch)
        membershipVersion = try container.decode(String.self, forKey: .membershipVersion)
        groupId = try container.decodeE2eeBytes(forKey: .groupId)
        groupInfo = try container.decodeE2eeBytes(forKey: .groupInfo)
        ratchetTree = try container.decodeE2eeBytes(forKey: .ratchetTree)
        welcome = try container.decodeE2eeBytesIfPresent(forKey: .welcome)
        recipients = try container.decode([MlsRebootstrapRecipientBody].self, forKey: .recipients)
    }
}

/// Request body for performing an External Join on an MLS group.
public struct ExternalJoinRequestBody: Encodable {
    /// TLS-serialized external commit bytes.
    public let commit: [UInt8]
    /// New epoch after the external join.
    public let groupInfo: [UInt8]
    public let operationId: String
    public let epoch: Int
    public let groupGeneration: Int
    public let groupId: [UInt8]?
    /// Project ID (required for ermis app).
    public let projectId: String?
    /// Two member IDs used to compute `channel_id` via hash (Messaging channels only).
    public let members: [String]?
    /// Additive hint observed from OpenMLS `ExternalJoinResult.isResync` (`B09`).
    public let isResync: Bool?

    public init(
        commit: Data,
        epoch: Int,
        groupInfo: Data,
        operationId: String,
        groupGeneration: Int = 0,
        groupId: Data? = nil,
        projectId: String? = nil,
        members: [String]? = nil,
        isResync: Bool? = nil
    ) {
        self.commit = commit.uint8Array
        self.groupInfo = groupInfo.uint8Array
        self.operationId = operationId
        self.epoch = epoch
        self.groupGeneration = groupGeneration
        self.groupId = groupId?.uint8Array
        self.projectId = projectId
        self.members = members
        self.isResync = isResync
    }

    enum CodingKeys: String, CodingKey {
        case commit
        case groupInfo = "group_info"
        case operationId = "operation_id"
        case epoch
        case groupGeneration = "group_generation"
        case groupId = "group_id"
        case projectId = "project_id"
        case members
        case isResync = "is_resync"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeE2eeBytes(commit, forKey: .commit)
        try container.encodeE2eeBytes(groupInfo, forKey: .groupInfo)
        try container.encode(operationId, forKey: .operationId)
        try container.encode(epoch, forKey: .epoch)
        try container.encode(groupGeneration, forKey: .groupGeneration)
        if let groupId {
            try container.encodeE2eeBytes(groupId, forKey: .groupId)
        }
        try container.encodeIfPresent(projectId, forKey: .projectId)
        try container.encodeIfPresent(members, forKey: .members)
        try container.encodeIfPresent(isResync, forKey: .isResync)
    }
}

/// Request body for POST /v1/e2ee/scope_sync.
///
/// Fetches all protocol + application + metadata events for each sync scope since the given
/// composite cursor. Each cursor is `{created_at, event_id}` where `created_at` is an RFC3339
/// timestamp string and `event_id` breaks ties between events sharing the same timestamp, so
/// pagination never skips or replays a same-timestamp event.
public struct E2eSyncRequestBody: Encodable {
    /// Per-scope composite cursors keyed by raw scope CID string (e.g. "team:ch001").
    /// For a parent channel scope this one cursor covers the parent channel, its non-gated
    /// topics, metadata, and the parent MLS protocol stream.
    public let cursors: [String: ScopeSyncCursorPayload]
    /// Maximum number of events per scope (the terminal equal-timestamp bucket may exceed it).
    public let limit: Int
    /// Cursor for the user-scoped `removed_channels` stream. Only removals after this
    /// `{removed_at, event_id}` are returned. `nil` on the first sync.
    public let removedCursor: RemovedSyncCursorPayload?

    public init(cursors: [String: ScopeSyncCursorPayload], limit: Int = 100, removedCursor: RemovedSyncCursorPayload? = nil) {
        self.cursors = cursors
        self.limit = limit
        self.removedCursor = removedCursor
    }

    enum CodingKeys: String, CodingKey {
        case cursors
        case limit
        case removedCursor = "removed_cursor"
    }
}

/// Query parameters for GET /v1/e2ee/channels/{type}/{id}/sync.
public struct E2eChannelSyncQuery: Encodable {
    /// Fetch events after this timestamp (milliseconds since Unix epoch). Required.
    public let since: Int64
    /// Maximum number of events to return (capped at 200 server-side).
    public let limit: Int

    public init(since: Int64, limit: Int = 100) {
        self.since = since
        self.limit = limit
    }
}

/// Request body for adding members to an MLS-enabled channel.
///
/// Carries both the member list and the MLS commit bundle produced by `addMember(to:memberKeyPackages:)`.
public struct AddMembersRequestBody: Encodable {
    /// User IDs to add to the channel.
    public let addMembers: [String]
    /// TLS-serialized commit bytes.
    public let commit: [UInt8]
    /// TLS-serialized welcome bytes.
    public let welcome: [UInt8]
    /// TLS-serialized ratchet tree bytes.
    public let ratchetTree: [UInt8]
    /// MLS group epoch after the commit.
    public let epoch: Int
    /// TLS-serialized GroupInfo bytes.
    public let groupInfo: [UInt8]
    /// Authoritative MLS group generation (optional for backward compatibility).
    public let groupGeneration: Int?
    /// Authoritative MLS GroupId bytes when `groupGeneration > 0`.
    public let groupId: [UInt8]?
    /// When `true`, admin directly adds members as active without pending invitation (`B04`).
    public let noPending: Bool?

    public init(
        addMembers: [String],
        commit: Data,
        welcome: Data,
        ratchetTree: Data,
        epoch: Int,
        groupInfo: Data,
        groupGeneration: Int? = nil,
        groupId: Data? = nil,
        noPending: Bool? = nil
    ) {
        self.addMembers = addMembers
        self.commit = commit.uint8Array
        self.welcome = welcome.uint8Array
        self.ratchetTree = ratchetTree.uint8Array
        self.epoch = epoch
        self.groupInfo = groupInfo.uint8Array
        self.groupGeneration = groupGeneration
        self.groupId = groupId?.uint8Array
        self.noPending = noPending
    }

    enum CodingKeys: String, CodingKey {
        case addMembers = "add_members"
        case commit
        case welcome
        case ratchetTree = "ratchet_tree"
        case epoch
        case groupInfo = "group_info"
        case groupGeneration = "group_generation"
        case groupId = "group_id"
        case noPending = "no_pending"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(addMembers, forKey: .addMembers)
        try container.encodeE2eeBytes(commit, forKey: .commit)
        try container.encodeE2eeBytes(welcome, forKey: .welcome)
        try container.encodeE2eeBytes(ratchetTree, forKey: .ratchetTree)
        try container.encode(epoch, forKey: .epoch)
        try container.encodeE2eeBytes(groupInfo, forKey: .groupInfo)
        try container.encodeIfPresent(groupGeneration, forKey: .groupGeneration)
        if let groupId {
            try container.encodeE2eeBytes(groupId, forKey: .groupId)
        }
        if noPending == true {
            try container.encode(true, forKey: .noPending)
        }
    }
}

public struct RemoveMembersRequestBody: Encodable {
    /// User IDs to remove from the channel.
    public let removeMembers: [String]
    /// Is leave group or admin kick, true if user leave group.
    public let selfRemove: Bool
    /// TLS-serialized commit bytes.
    public let commit: [UInt8]
    /// MLS group epoch after the commit.
    public let epoch: Int
    /// TLS-serialized GroupInfo bytes.
    public let groupInfo: [UInt8]
    /// Authoritative MLS group generation (optional for backward compatibility).
    public let groupGeneration: Int?
    /// Authoritative MLS GroupId bytes when `groupGeneration > 0`.
    public let groupId: [UInt8]?

    public init(
        removeMembers: [String],
        selfRemove: Bool,
        commit: Data,
        epoch: Int,
        groupInfo: Data,
        groupGeneration: Int? = nil,
        groupId: Data? = nil
    ) {
        self.removeMembers = removeMembers
        self.selfRemove = selfRemove
        self.commit = commit.uint8Array
        self.epoch = epoch
        self.groupInfo = groupInfo.uint8Array
        self.groupGeneration = groupGeneration
        self.groupId = groupId?.uint8Array
    }

    enum CodingKeys: String, CodingKey {
        case removeMembers = "remove_members"
        case selfRemove = "self_remove"
        case commit
        case epoch
        case groupInfo = "group_info"
        case groupGeneration = "group_generation"
        case groupId = "group_id"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(removeMembers, forKey: .removeMembers)
        try container.encode(selfRemove, forKey: .selfRemove)
        try container.encodeE2eeBytes(commit, forKey: .commit)
        try container.encode(epoch, forKey: .epoch)
        try container.encodeE2eeBytes(groupInfo, forKey: .groupInfo)
        try container.encodeIfPresent(groupGeneration, forKey: .groupGeneration)
        if let groupId {
            try container.encodeE2eeBytes(groupId, forKey: .groupId)
        }
    }
}

public struct LeaveChannelRequestBody: Encodable {
    /// User IDs to remove from the channel.
    /// Omitted (`nil`) when using Bellboy's implicit self-remove contract (`{"self_remove": true}`).
    public let removeMembers: [String]?
    /// Is leave group or admin kick, true if user leave group.
    public let selfRemove: Bool
    /// Optional leave reason persisted into `member_removal_history`.
    public let reason: String?

    public init(
        removeMembers: [String],
        selfRemove: Bool,
        reason: String? = nil
    ) {
        self.removeMembers = removeMembers
        self.selfRemove = selfRemove
        let trimmedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.reason = (trimmedReason?.isEmpty == false) ? trimmedReason : nil
    }

    /// Creates an implicit self-remove body (`#7`) encoding strictly `{"self_remove": true}`
    /// (plus optional non-blank `"reason"`), omitting `"remove_members"` completely so
    /// Bellboy's `EditChannelRequestBody::SelfRemove` (`#[serde(deny_unknown_fields)]`) matches.
    public static func implicitSelfRemove(reason: String? = nil) -> LeaveChannelRequestBody {
        LeaveChannelRequestBody(implicitReason: reason)
    }

    private init(implicitReason reason: String?) {
        self.removeMembers = nil
        self.selfRemove = true
        let trimmedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.reason = (trimmedReason?.isEmpty == false) ? trimmedReason : nil
    }

    enum CodingKeys: String, CodingKey {
        case removeMembers = "remove_members"
        case selfRemove = "self_remove"
        case reason
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let removeMembers {
            try container.encode(removeMembers, forKey: .removeMembers)
        }
        try container.encode(selfRemove, forKey: .selfRemove)
        try container.encodeIfPresent(reason, forKey: .reason)
    }
}


public struct EnableEncryptionRequestBody: Encodable {
    /// Optional legacy TLS-serialized commit bytes. Omitted (`nil`) on B05+ bootstrap requests (`#6`)
    /// because Bellboy never broadcasts bootstrap commits (creator merges locally in OpenMLS).
    public let commit: [UInt8]?
    public let welcome: [UInt8]
    public let ratchetTree: [UInt8]
    public let epoch: Int
    public let groupInfo: [UInt8]
    public let welcomeTargetUserIds: [String]?

    public init(
        commit: Data? = nil,
        welcome: Data,
        ratchetTree: Data,
        epoch: Int,
        groupInfo: Data,
        welcomeTargetUserIds: [String]? = nil
    ) {
        self.commit = commit?.uint8Array
        self.welcome = welcome.uint8Array
        self.ratchetTree = ratchetTree.uint8Array
        self.epoch = epoch
        self.groupInfo = groupInfo.uint8Array
        self.welcomeTargetUserIds = welcomeTargetUserIds
    }

    enum CodingKeys: String, CodingKey {
        case commit
        case welcome
        case ratchetTree = "ratchet_tree"
        case epoch
        case groupInfo = "group_info"
        case welcomeTargetUserIds = "welcome_target_user_ids"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeE2eeBytesIfPresent(self.commit, forKey: .commit)
        if !self.welcome.isEmpty {
            try container.encodeE2eeBytes(self.welcome, forKey: .welcome)
            if let targets = self.welcomeTargetUserIds {
                try container.encode(targets, forKey: .welcomeTargetUserIds)
            }
        }
        try container.encodeE2eeBytes(self.ratchetTree, forKey: .ratchetTree)
        try container.encode(self.epoch, forKey: .epoch)
        try container.encodeE2eeBytes(self.groupInfo, forKey: .groupInfo)
    }
}

public struct BanMembersRequestBody: Encodable {
    public let banMembers: [String]
    public let commit: [UInt8]?
    public let epoch: Int?
    public let groupInfo: [UInt8]?
    public let groupGeneration: Int?
    public let groupId: [UInt8]?

    public init(
        banMembers: [String],
        commit: Data? = nil,
        epoch: Int? = nil,
        groupInfo: Data? = nil,
        groupGeneration: Int? = nil,
        groupId: Data? = nil
    ) {
        self.banMembers = banMembers
        self.commit = commit?.uint8Array
        self.epoch = epoch
        self.groupInfo = groupInfo?.uint8Array
        self.groupGeneration = groupGeneration
        self.groupId = groupId?.uint8Array
    }

    enum CodingKeys: String, CodingKey {
        case banMembers = "ban_members"
        case commit
        case epoch
        case groupInfo = "group_info"
        case groupGeneration = "group_generation"
        case groupId = "group_id"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(banMembers, forKey: .banMembers)
        if let commit {
            try container.encodeE2eeBytes(commit, forKey: .commit)
        }
        try container.encodeIfPresent(epoch, forKey: .epoch)
        if let groupInfo {
            try container.encodeE2eeBytes(groupInfo, forKey: .groupInfo)
        }
        try container.encodeIfPresent(groupGeneration, forKey: .groupGeneration)
        if let groupId {
            try container.encodeE2eeBytes(groupId, forKey: .groupId)
        }
    }
}

public struct RestrictMembersRequestBody: Encodable {
    public let restrictMembers: [String]
    public let durationSecs: Int?
    public let until: String?

    public init(restrictMembers: [String], durationSecs: Int? = nil, until: String? = nil) {
        self.restrictMembers = restrictMembers
        self.durationSecs = durationSecs
        self.until = until
    }

    enum CodingKeys: String, CodingKey {
        case restrictMembers = "restrict_members"
        case durationSecs = "duration_secs"
        case until
    }
}

public struct UnrestrictMembersRequestBody: Encodable {
    public let unrestrictMembers: [String]

    public init(unrestrictMembers: [String]) {
        self.unrestrictMembers = unrestrictMembers
    }

    enum CodingKeys: String, CodingKey {
        case unrestrictMembers = "unrestrict_members"
    }
}

/// Request body for committing an MLS eviction (ghost cleanup) after a self-leave.
///
/// Only performs MLS group cleanup — does NOT change channel membership.
/// The target users were already removed from the channel by the self-leave event.
public struct CommitEvictionRequestBody: Encodable {
    /// User IDs of the ghost members to remove from the MLS group (trimmed & deduplicated).
    public let targetUserIds: [String]
    /// TLS-serialized commit bytes for the member removal.
    public let commit: [UInt8]
    /// TLS-serialized GroupInfo bytes after the commit.
    public let groupInfo: [UInt8]
    /// MLS group epoch before the commit (pre-merge epoch).
    public let epoch: Int
    /// Optional authoritative MLS group generation.
    public let groupGeneration: UInt64?
    /// Optional base64-encoded authoritative MLS GroupId (when `groupGeneration > 0` or explicitly set).
    public let groupId: String?

    /// Trims whitespace, removes blank entries, deduplicates, and sorts target user IDs
    /// canonically to match Bellboy's `normalize_commit_eviction_targets`.
    public static func normalizeTargetUserIds(_ raw: [String]) -> [String] {
        Array(
            Set(
                raw
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        ).sorted()
    }

    public init(
        targetUserIds: [String],
        commit: Data,
        groupInfo: Data,
        epoch: Int,
        groupGeneration: UInt64? = nil,
        groupId: String? = nil
    ) {
        self.targetUserIds = Self.normalizeTargetUserIds(targetUserIds)
        self.commit = commit.uint8Array
        self.groupInfo = groupInfo.uint8Array
        self.epoch = epoch
        self.groupGeneration = groupGeneration
        let trimmedGroupId = groupId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.groupId = (trimmedGroupId?.isEmpty == false) ? trimmedGroupId : nil
    }

    public init(
        targetUserIds: [String],
        commit: Data,
        groupInfo: Data,
        epoch: Int,
        groupGeneration: UInt64? = nil,
        groupIdData: Data?
    ) {
        self.init(
            targetUserIds: targetUserIds,
            commit: commit,
            groupInfo: groupInfo,
            epoch: epoch,
            groupGeneration: groupGeneration,
            groupId: groupIdData.flatMap { $0.isEmpty ? nil : $0.base64EncodedString() }
        )
    }

    enum CodingKeys: String, CodingKey {
        case targetUserIds = "target_user_ids"
        case commit
        case groupInfo = "group_info"
        case epoch
        case groupGeneration = "group_generation"
        case groupId = "group_id"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(targetUserIds, forKey: .targetUserIds)
        try container.encodeE2eeBytes(commit, forKey: .commit)
        try container.encodeE2eeBytes(groupInfo, forKey: .groupInfo)
        try container.encode(epoch, forKey: .epoch)
        try container.encodeIfPresent(groupGeneration, forKey: .groupGeneration)
        try container.encodeIfPresent(groupId, forKey: .groupId)
    }
}

public struct GiPublicationTarget: Encodable {
    let groupGeneration: UInt64
    let groupId: String?
    enum CodingKeys: String, CodingKey { case groupGeneration = "group_generation", groupId = "group_id" }
}

// MARK: - DEC084 Batch External Join Request Bodies (B08)

/// Single channel selector for `POST /v1/e2ee/channels/group_info/batch` (`B08`).
public struct BatchGroupInfoChannelRequest: Encodable, Equatable, Sendable {
    public let cid: String
    public let projectId: String?

    public init(cid: String, projectId: String? = nil) {
        self.cid = cid
        self.projectId = KeyPackageIdempotency.validUuidOrNil(projectId)
    }

    enum CodingKeys: String, CodingKey {
        case cid
        case projectId = "project_id"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(cid, forKey: .cid)
        try container.encodeIfPresent(projectId, forKey: .projectId)
    }
}

/// Request body for `POST /v1/e2ee/channels/group_info/batch` (`B08`).
public struct BatchGetGroupInfoRequestBody: Encodable, Equatable, Sendable {
    public let channels: [BatchGroupInfoChannelRequest]

    public init(channels: [BatchGroupInfoChannelRequest]) {
        self.channels = channels
    }
}

/// Single item in `POST /v1/e2ee/channels/batch_external_join` (`B08`).
///
/// Requires a mandatory non-nil lowercase UUID `operation_id`, canonical base64 `commit`,
/// `group_info`, and optional `group_id`.
public struct BatchExternalJoinItemRequest: Encodable, Equatable, Sendable {
    public let cid: String
    public let projectId: String?
    public let operationId: String
    public let epoch: UInt64
    public let groupGeneration: UInt64
    public let groupId: [UInt8]?
    public let commit: [UInt8]
    public let groupInfo: [UInt8]
    /// Additive hint observed from OpenMLS `ExternalJoinResult.isResync` (`B09`).
    public let isResync: Bool?

    public init(
        cid: String,
        projectId: String? = nil,
        operationId: String,
        epoch: UInt64,
        groupGeneration: UInt64 = 0,
        groupId: Data? = nil,
        commit: Data,
        groupInfo: Data,
        isResync: Bool? = nil
    ) {
        self.cid = cid
        self.projectId = KeyPackageIdempotency.validUuidOrNil(projectId)
        self.operationId = operationId.lowercased()
        self.epoch = epoch
        self.groupGeneration = groupGeneration
        self.groupId = groupId?.uint8Array
        self.commit = commit.uint8Array
        self.groupInfo = groupInfo.uint8Array
        self.isResync = isResync
    }

    enum CodingKeys: String, CodingKey {
        case cid
        case projectId = "project_id"
        case operationId = "operation_id"
        case epoch
        case groupGeneration = "group_generation"
        case groupId = "group_id"
        case commit
        case groupInfo = "group_info"
        case isResync = "is_resync"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(cid, forKey: .cid)
        try container.encodeIfPresent(projectId, forKey: .projectId)
        try container.encode(operationId, forKey: .operationId)
        try container.encode(epoch, forKey: .epoch)
        try container.encode(groupGeneration, forKey: .groupGeneration)
        if let groupId {
            try container.encodeE2eeBytes(groupId, forKey: .groupId)
        }
        try container.encodeE2eeBytes(commit, forKey: .commit)
        try container.encodeE2eeBytes(groupInfo, forKey: .groupInfo)
        try container.encodeIfPresent(isResync, forKey: .isResync)
    }
}

/// Request body for `POST /v1/e2ee/channels/batch_external_join` (`B08`).
public struct BatchExternalJoinRequestBody: Encodable, Equatable, Sendable {
    public let items: [BatchExternalJoinItemRequest]

    public init(items: [BatchExternalJoinItemRequest]) {
        self.items = items
    }
}

/// Single `(cid, operation_id)` lookup selector for `POST /v1/e2ee/channels/external_join/receipts/batch` (`B08`).
public struct BatchExternalJoinReceiptQueryItem: Encodable, Equatable, Sendable {
    public let cid: String
    public let operationId: String
    public let projectId: String?

    public init(cid: String, operationId: String, projectId: String? = nil) {
        self.cid = cid
        self.operationId = operationId.lowercased()
        self.projectId = KeyPackageIdempotency.validUuidOrNil(projectId)
    }

    enum CodingKeys: String, CodingKey {
        case cid
        case operationId = "operation_id"
        case projectId = "project_id"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(cid, forKey: .cid)
        try container.encode(operationId, forKey: .operationId)
        try container.encodeIfPresent(projectId, forKey: .projectId)
    }
}

/// Request body for `POST /v1/e2ee/channels/external_join/receipts/batch` (`B08`).
public struct BatchExternalJoinReceiptsRequestBody: Encodable, Equatable, Sendable {
    public let items: [BatchExternalJoinReceiptQueryItem]

    public init(items: [BatchExternalJoinReceiptQueryItem]) {
        self.items = items
    }
}
