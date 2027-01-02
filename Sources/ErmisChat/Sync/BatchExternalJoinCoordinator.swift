//
// Copyright 2026 Ermis Inc.
//

import CryptoKit
import Foundation

// MARK: - Profile & Multi-Dimensional Configuration (DEC084 / B08)

/// Runtime device/extension resource profile controlling Batch External Join dimensions.
///
/// Never hardcode 25 items per batch: constrained environments (iOS Notification Service
/// Extension, Share Extension, or low-RAM devices) automatically shrink batch item count
/// to `10...15` (default `12`) and cap request/response byte budgets at `2 MiB`.
public enum BatchExternalJoinProfile: String, Equatable, Sendable {
    case standard
    case constrained

    /// Automatically selects `.constrained` inside app extensions (e.g. iOS NSE) or on
    /// devices with `< 3 GiB` physical RAM; otherwise selects `.standard`.
    public static func detect(
        isAppExtension: Bool? = nil,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        isLowPowerModeEnabled: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    ) -> BatchExternalJoinProfile {
        let lowRamThresholdBytes: UInt64 = 3 * 1024 * 1024 * 1024 // 3 GiB
        let runningInExtension = isAppExtension ?? Bundle.main.isAppExtension
        if runningInExtension || physicalMemoryBytes < lowRamThresholdBytes || isLowPowerModeEnabled {
            return .constrained
        }
        return .standard
    }
}

/// Multi-dimensional bounding configuration for DEC084 Batch External Join (`B08`).
public struct BatchExternalJoinConfig: Equatable, Sendable {
    public static let serverMaxItemsHardCap = 25
    public static let serverMaxRequestBytesHardCap = 8 * 1024 * 1024 // 8 MiB
    public static let serverMaxResponseBytesHardCap = 8 * 1024 * 1024 // 8 MiB
    public static let minByteBudgetFloor = 64 * 1024 // 64 KiB
    public static let constrainedDefaultMaxItems = 12 // Spec: 10..15
    public static let constrainedMaxByteBudget = 2 * 1024 * 1024 // 2 MiB

    public var profile: BatchExternalJoinProfile
    public var maxItemsPerBatch: Int
    public var maxRequestBytes: Int
    public var maxResponseBytes: Int
    /// Maximum foreground priority channels peeled off to `P0` Reserved Foreground Slots (`1...3`).
    public var foregroundPriorityLimit: Int
    /// Bounded selective retry rounds for `retryable == true` items (e.g. `epoch_stale`).
    public var maxRetryRounds: Int
    /// Client-side kill-switch; Batch External Join runs ONLY when BOTH this flag AND server
    /// `capabilities.features.batchExternalJoin` are `true`.
    public var clientFeatureEnabled: Bool
    /// Conservative assumed GroupInfo byte size when no per-channel size hint is known.
    public var defaultEstimatedGroupInfoBytes: Int

    public init(
        profile: BatchExternalJoinProfile = .standard,
        maxItemsPerBatch: Int? = nil,
        maxRequestBytes: Int? = nil,
        maxResponseBytes: Int? = nil,
        foregroundPriorityLimit: Int? = nil,
        maxRetryRounds: Int? = nil,
        clientFeatureEnabled: Bool = true,
        defaultEstimatedGroupInfoBytes: Int = 8 * 1024
    ) {
        self.profile = profile
        let defaultItems = profile == .constrained
            ? Self.constrainedDefaultMaxItems
            : Self.serverMaxItemsHardCap
        let defaultBytes = profile == .constrained
            ? Self.constrainedMaxByteBudget
            : Self.serverMaxRequestBytesHardCap
        let maxItemsCeiling = profile == .constrained ? 15 : Self.serverMaxItemsHardCap
        let maxBytesCeiling = profile == .constrained
            ? Self.constrainedMaxByteBudget
            : Self.serverMaxRequestBytesHardCap

        self.maxItemsPerBatch = min(max(1, maxItemsPerBatch ?? defaultItems), maxItemsCeiling)
        self.maxRequestBytes = min(
            max(Self.minByteBudgetFloor, maxRequestBytes ?? defaultBytes),
            maxBytesCeiling
        )
        self.maxResponseBytes = min(
            max(Self.minByteBudgetFloor, maxResponseBytes ?? defaultBytes),
            maxBytesCeiling
        )
        let defaultFg = profile == .constrained ? 1 : 3
        self.foregroundPriorityLimit = min(max(1, foregroundPriorityLimit ?? defaultFg), 3)
        let defaultRetries = profile == .constrained ? 2 : 3
        self.maxRetryRounds = min(max(0, maxRetryRounds ?? defaultRetries), 3)
        self.clientFeatureEnabled = clientFeatureEnabled
        self.defaultEstimatedGroupInfoBytes = max(512, defaultEstimatedGroupInfoBytes)
    }

    public static func automatic(
        isAppExtension: Bool? = nil,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        isLowPowerModeEnabled: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    ) -> BatchExternalJoinConfig {
        BatchExternalJoinConfig(
            profile: BatchExternalJoinProfile.detect(
                isAppExtension: isAppExtension,
                physicalMemoryBytes: physicalMemoryBytes,
                isLowPowerModeEnabled: isLowPowerModeEnabled
            )
        )
    }
}

// MARK: - Channel Descriptors & Prepared Candidates

/// Describes one missing-MLS channel entering the Batch External Join pipeline.
public struct BatchExternalJoinChannelDescriptor: Equatable, Sendable {
    public let cid: ChannelId
    public let projectId: String?
    /// Non-nil when this channel is a gated child topic whose parent channel must join first.
    public let parentCid: String?
    public let isGatedTopic: Bool
    public let isForeground: Bool
    public let sortRank: Int
    /// Optional GroupInfo raw byte estimate (e.g. from member count) for dynamic response budgeting.
    public let estimatedGroupInfoBytes: Int?
    public let requiresActiveMemberRecovery: Bool
    public let replaceRetainedGroup: Bool

    public init(
        cid: ChannelId,
        projectId: String? = nil,
        parentCid: String? = nil,
        isGatedTopic: Bool? = nil,
        isForeground: Bool = false,
        sortRank: Int = 0,
        estimatedGroupInfoBytes: Int? = nil,
        requiresActiveMemberRecovery: Bool = false,
        replaceRetainedGroup: Bool = false
    ) {
        self.cid = cid
        self.projectId = KeyPackageIdempotency.validUuidOrNil(projectId ?? cid.projectId)
        let trimmedParent = parentCid?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.parentCid = (trimmedParent?.isEmpty == false) ? trimmedParent : nil
        self.isGatedTopic = isGatedTopic ?? (cid.type == .topic || self.parentCid != nil)
        self.isForeground = isForeground
        self.sortRank = sortRank
        self.estimatedGroupInfoBytes = estimatedGroupInfoBytes.map { max(0, $0) }
        self.requiresActiveMemberRecovery = requiresActiveMemberRecovery
        self.replaceRetainedGroup = replaceRetainedGroup
    }
}

/// Locally staged isolated External Commit candidate ready for `POST /v1/e2ee/channels/batch_external_join`.
struct BatchExternalJoinPreparedCandidate: Sendable {
    let descriptor: BatchExternalJoinChannelDescriptor
    let operationId: String
    let epoch: UInt64
    let groupGeneration: UInt64
    let groupId: Data?
    let commit: Data
    let groupInfo: Data
    let commitSha256: String
    let groupInfoSha256: String
    /// Observed from OpenMLS `ExternalJoinResult.isResync` (`B09`).
    let isResync: Bool
    /// Observed from OpenMLS `ExternalJoinResult.removedOwnLeafIndex` (`B09`).
    let removedOwnLeafIndex: UInt32?
    /// Opaque storage token (e.g. frozen `MlsClient.GroupGenerationMarker` + live `Group` handle).
    let storageContext: AnySendableBox?

    init(
        descriptor: BatchExternalJoinChannelDescriptor,
        operationId: String,
        epoch: UInt64,
        groupGeneration: UInt64,
        groupId: Data?,
        commit: Data,
        groupInfo: Data,
        isResync: Bool = false,
        removedOwnLeafIndex: UInt32? = nil,
        storageContext: AnySendableBox? = nil
    ) {
        self.descriptor = descriptor
        self.operationId = operationId.lowercased()
        self.epoch = epoch
        self.groupGeneration = groupGeneration
        self.groupId = groupId
        self.commit = commit
        self.groupInfo = groupInfo
        self.commitSha256 = SHA256.hash(data: commit).map { String(format: "%02x", $0) }.joined()
        self.groupInfoSha256 = SHA256.hash(data: groupInfo).map { String(format: "%02x", $0) }.joined()
        self.isResync = isResync
        self.removedOwnLeafIndex = removedOwnLeafIndex
        self.storageContext = storageContext
    }

    var expectedGroupIdForReceipt: Data? {
        groupGeneration > 0 ? groupId : nil
    }

    var wireItem: BatchExternalJoinItemRequest {
        BatchExternalJoinItemRequest(
            cid: descriptor.cid.rawValue,
            projectId: descriptor.projectId,
            operationId: operationId,
            epoch: epoch,
            groupGeneration: groupGeneration,
            groupId: groupId,
            commit: commit,
            groupInfo: groupInfo,
            isResync: isResync
        )
    }

    var receiptQueryItem: BatchExternalJoinReceiptQueryItem {
        BatchExternalJoinReceiptQueryItem(
            cid: descriptor.cid.rawValue,
            operationId: operationId,
            projectId: descriptor.projectId
        )
    }
}

// MARK: - Multi-Dimensional Dynamic Batch Packager

/// Pure, deterministic multi-dimensional batch packager (`B08` Spec §3 & Contract §3.1).
///
/// Enforces item caps, request & worst-case response byte caps, constrained-RAM profiles,
/// Parent -> Gated Topic dependency ordering, Foreground-First Split, and `413` auto-halving.
enum BatchExternalJoinPackager {
    /// Mirrors Bellboy's `BATCH_RESPONSE_ENVELOPE_OVERHEAD_BYTES` (`128 B`).
    static let paginatedEnvelopeOverheadBytes = 128
    /// Mirrors Bellboy's `BATCH_EXTERNAL_JOIN_ENVELOPE_OVERHEAD_BYTES` (`64 B`).
    static let externalJoinEnvelopeOverheadBytes = 64
    /// Mirrors Bellboy's `BATCH_EXTERNAL_JOIN_ITEM_FIXED_RESPONSE_OVERHEAD_BYTES` (`1600 B`).
    static let externalJoinItemFixedResponseOverheadBytes = 1_600
    /// Mirrors Bellboy's `MAX_EXTERNAL_JOIN_GROUP_ID_BYTES` (`1024 B`).
    static let maxExternalJoinGroupIdBytes = 1_024
    /// Conservative per-item JSON framing overhead in `POST /batch_external_join` request bodies.
    static let externalJoinItemFixedRequestOverheadBytes = 280
    /// Conservative per-item JSON framing overhead in `POST /group_info/batch` response bodies.
    static let groupInfoItemFixedResponseOverheadBytes = 512
    /// Conservative per-item JSON framing overhead in `POST /external_join/receipts/batch` response bodies.
    static let receiptItemFixedResponseOverheadBytes = 1_800

    static func base64Length(forRawBytes rawBytes: Int) -> Int {
        guard rawBytes > 0 else { return 0 }
        return ((rawBytes + 2) / 3) * 4
    }

    static func conservativeJsonStringBytes(_ string: String) -> Int {
        // Account for JSON quotes + worst-case escaping overhead on non-ASCII/special chars.
        let utf8Count = string.utf8.count
        var extraEscapes = 0
        for scalar in string.unicodeScalars {
            if scalar == "\"" || scalar == "\\" || scalar.value < 0x20 {
                extraEscapes += 5
            }
        }
        return utf8Count + extraEscapes + 2
    }

    /// Deduplicates by `cid.rawValue` (preserving highest-priority/foreground entry) and orders
    /// all parent/standalone channels strictly BEFORE gated child topics while preserving
    /// relative priority (`isForeground`, `sortRank`, deterministic `cid` tie-break).
    static func orderParentBeforeGatedTopics(
        _ descriptors: [BatchExternalJoinChannelDescriptor]
    ) -> [BatchExternalJoinChannelDescriptor] {
        var deduped: [String: BatchExternalJoinChannelDescriptor] = [:]
        deduped.reserveCapacity(descriptors.count)
        for item in descriptors {
            let key = item.cid.rawValue
            if let existing = deduped[key] {
                if (!existing.isForeground && item.isForeground) || item.sortRank < existing.sortRank {
                    deduped[key] = item
                }
            } else {
                deduped[key] = item
            }
        }

        let all = Array(deduped.values)
        let parents = all.filter { !$0.isGatedTopic }
        let topics = all.filter { $0.isGatedTopic }

        let sortRule: (BatchExternalJoinChannelDescriptor, BatchExternalJoinChannelDescriptor) -> Bool = { lhs, rhs in
            if lhs.isForeground != rhs.isForeground { return lhs.isForeground }
            if lhs.sortRank != rhs.sortRank { return lhs.sortRank < rhs.sortRank }
            return lhs.cid.rawValue < rhs.cid.rawValue
        }

        return parents.sorted(by: sortRule) + topics.sorted(by: sortRule)
    }

    /// Partitions channels into ordered dependency waves so any parent channel in the pending set
    /// is ALWAYS executed and committed in an earlier wave than its gated child topics (avoiding
    /// intra-batch concurrency races on Bellboy where up to 8 items execute in parallel).
    static func partitionDependencyWaves(
        _ descriptors: [BatchExternalJoinChannelDescriptor]
    ) -> [[BatchExternalJoinChannelDescriptor]] {
        let ordered = orderParentBeforeGatedTopics(descriptors)
        guard !ordered.isEmpty else { return [] }

        let pendingNonTopics = Set(ordered.filter { !$0.isGatedTopic }.map(\.cid.rawValue))
        var wave0: [BatchExternalJoinChannelDescriptor] = []
        var wave1: [BatchExternalJoinChannelDescriptor] = []

        for item in ordered {
            if item.isGatedTopic, let parent = item.parentCid, pendingNonTopics.contains(parent) {
                wave1.append(item)
            } else if item.isGatedTopic && !pendingNonTopics.isEmpty {
                // Even if parentCid metadata was omitted, keep gated topics strictly after
                // pending parent channels in the same run.
                wave1.append(item)
            } else {
                wave0.append(item)
            }
        }

        var waves: [[BatchExternalJoinChannelDescriptor]] = []
        if !wave0.isEmpty { waves.append(wave0) }
        if !wave1.isEmpty { waves.append(wave1) }
        return waves
    }

    /// Foreground-First Split (`B08` Contract §3.2):
    /// Peels off explicitly selected foreground channel(s) — or the top `1...foregroundPriorityLimit`
    /// priority channels when `autoSelectTopForeground` is `true` — to run immediately on `P0`
    /// Reserved Foreground Slots while sending all remaining channels to `P3` Batch External Join.
    static func splitForegroundAndBackground(
        _ descriptors: [BatchExternalJoinChannelDescriptor],
        explicitForegroundCids: Set<String> = [],
        foregroundPriorityLimit: Int = 3,
        autoSelectTopForeground: Bool = true
    ) -> (foreground: [BatchExternalJoinChannelDescriptor], background: [BatchExternalJoinChannelDescriptor]) {
        let clampedLimit = max(1, min(3, foregroundPriorityLimit))
        let annotated = descriptors.map { item -> BatchExternalJoinChannelDescriptor in
            let fg = item.isForeground || explicitForegroundCids.contains(item.cid.rawValue)
            guard fg != item.isForeground else { return item }
            return BatchExternalJoinChannelDescriptor(
                cid: item.cid,
                projectId: item.projectId,
                parentCid: item.parentCid,
                isGatedTopic: item.isGatedTopic,
                isForeground: fg,
                sortRank: item.sortRank,
                estimatedGroupInfoBytes: item.estimatedGroupInfoBytes,
                requiresActiveMemberRecovery: item.requiresActiveMemberRecovery,
                replaceRetainedGroup: item.replaceRetainedGroup
            )
        }

        let ordered = orderParentBeforeGatedTopics(annotated)
        guard !ordered.isEmpty else { return ([], []) }

        var foreground: [BatchExternalJoinChannelDescriptor] = []
        var background: [BatchExternalJoinChannelDescriptor] = []

        let explicitlyMarked = ordered.filter(\.isForeground)
        if !explicitlyMarked.isEmpty {
            // If an explicitly selected foreground channel is a gated topic whose parent is ALSO
            // in the pending set, promote that parent into foreground ahead of the child topic so
            // parent MLS state is always established first.
            var fgSet = Set(explicitlyMarked.map(\.cid.rawValue))
            let byCid = Dictionary(uniqueKeysWithValues: ordered.map { ($0.cid.rawValue, $0) })
            for item in explicitlyMarked where item.isGatedTopic {
                if let parentCid = item.parentCid, byCid[parentCid] != nil {
                    fgSet.insert(parentCid)
                }
            }
            foreground = orderParentBeforeGatedTopics(ordered.filter { fgSet.contains($0.cid.rawValue) })
            background = ordered.filter { !fgSet.contains($0.cid.rawValue) }
        } else if autoSelectTopForeground {
            let fgCount = min(clampedLimit, ordered.count)
            foreground = Array(ordered.prefix(fgCount)).map { item in
                BatchExternalJoinChannelDescriptor(
                    cid: item.cid,
                    projectId: item.projectId,
                    parentCid: item.parentCid,
                    isGatedTopic: item.isGatedTopic,
                    isForeground: true,
                    sortRank: item.sortRank,
                    estimatedGroupInfoBytes: item.estimatedGroupInfoBytes,
                    requiresActiveMemberRecovery: item.requiresActiveMemberRecovery,
                    replaceRetainedGroup: item.replaceRetainedGroup
                )
            }
            background = Array(ordered.dropFirst(fgCount))
        } else {
            background = ordered
        }

        return (foreground, background)
    }

    // MARK: - GroupInfo Batch Packing

    static func estimateGroupInfoRequestItemBytes(_ item: BatchExternalJoinChannelDescriptor) -> Int {
        let cidBytes = conservativeJsonStringBytes(item.cid.rawValue)
        let projectBytes = item.projectId.map { conservativeJsonStringBytes($0) + 16 } ?? 0
        return 32 + cidBytes + projectBytes
    }

    static func estimateGroupInfoResponseItemBytes(
        _ item: BatchExternalJoinChannelDescriptor,
        defaultEstimatedGroupInfoBytes: Int
    ) -> Int {
        let rawGi = item.estimatedGroupInfoBytes ?? defaultEstimatedGroupInfoBytes
        let giB64 = base64Length(forRawBytes: rawGi)
        let cidBytes = conservativeJsonStringBytes(item.cid.rawValue)
        return groupInfoItemFixedResponseOverheadBytes + cidBytes + giB64
    }

    /// Dynamically packs `POST /v1/e2ee/channels/group_info/batch` requests bounding item count,
    /// request JSON bytes, and estimated response JSON bytes simultaneously.
    static func packGroupInfoBatches(
        _ descriptors: [BatchExternalJoinChannelDescriptor],
        config: BatchExternalJoinConfig
    ) -> [[BatchExternalJoinChannelDescriptor]] {
        guard !descriptors.isEmpty else { return [] }
        var batches: [[BatchExternalJoinChannelDescriptor]] = []
        var current: [BatchExternalJoinChannelDescriptor] = []
        var currentReqBytes = paginatedEnvelopeOverheadBytes
        var currentRespBytes = paginatedEnvelopeOverheadBytes

        for item in descriptors {
            let itemReq = estimateGroupInfoRequestItemBytes(item) + 1
            let itemResp = estimateGroupInfoResponseItemBytes(
                item,
                defaultEstimatedGroupInfoBytes: config.defaultEstimatedGroupInfoBytes
            ) + 1

            let exceedsCount = current.count >= config.maxItemsPerBatch
            let exceedsReq = !current.isEmpty && (currentReqBytes + itemReq > config.maxRequestBytes)
            let exceedsResp = !current.isEmpty && (currentRespBytes + itemResp > config.maxResponseBytes)

            if exceedsCount || exceedsReq || exceedsResp {
                batches.append(current)
                current = []
                currentReqBytes = paginatedEnvelopeOverheadBytes
                currentRespBytes = paginatedEnvelopeOverheadBytes
            }

            current.append(item)
            currentReqBytes += itemReq
            currentRespBytes += itemResp
        }

        if !current.isEmpty {
            batches.append(current)
        }
        return batches
    }

    // MARK: - Batch External Join Packing

    /// Conservative serialized JSON request size estimate for a single `BatchExternalJoinItemRequest`.
    static func estimateExternalJoinRequestItemBytes(_ candidate: BatchExternalJoinPreparedCandidate) -> Int {
        let cidBytes = conservativeJsonStringBytes(candidate.descriptor.cid.rawValue)
        let projectBytes = candidate.descriptor.projectId.map { conservativeJsonStringBytes($0) + 16 } ?? 0
        let gidB64 = candidate.groupId.map { base64Length(forRawBytes: $0.count) + 16 } ?? 0
        let commitB64 = base64Length(forRawBytes: candidate.commit.count)
        let giB64 = base64Length(forRawBytes: candidate.groupInfo.count)
        return externalJoinItemFixedRequestOverheadBytes + cidBytes + projectBytes + gidB64 + commitB64 + giB64
    }

    /// Mirrors Bellboy's pre-execution response upper bound (`estimate_batch_external_join_response_upper_bound`)
    /// so clients proactively split before hitting HTTP `413 Payload Too Large`.
    static func estimateExternalJoinResponseItemUpperBound(_ candidate: BatchExternalJoinPreparedCandidate) -> Int {
        let cidBytes = conservativeJsonStringBytes(candidate.descriptor.cid.rawValue)
        let boundedGidRaw = min(candidate.groupId?.count ?? 0, maxExternalJoinGroupIdBytes)
        let gidB64 = base64Length(forRawBytes: boundedGidRaw)
        return externalJoinItemFixedResponseOverheadBytes + (cidBytes * 3) + gidB64
    }

    /// Dynamically packs prepared candidates for `POST /v1/e2ee/channels/batch_external_join`
    /// respecting item cap, request byte cap (`<= 8 MiB` standard / `<= 2 MiB` constrained),
    /// and Bellboy's pre-execution response upper bound simultaneously.
    static func packExternalJoinBatches(
        _ candidates: [BatchExternalJoinPreparedCandidate],
        config: BatchExternalJoinConfig
    ) -> [[BatchExternalJoinPreparedCandidate]] {
        guard !candidates.isEmpty else { return [] }
        var batches: [[BatchExternalJoinPreparedCandidate]] = []
        var current: [BatchExternalJoinPreparedCandidate] = []
        var currentReqBytes = externalJoinEnvelopeOverheadBytes
        var currentRespBytes = externalJoinEnvelopeOverheadBytes

        for candidate in candidates {
            let itemReq = estimateExternalJoinRequestItemBytes(candidate) + 1
            let itemResp = estimateExternalJoinResponseItemUpperBound(candidate) + 1

            let exceedsCount = current.count >= config.maxItemsPerBatch
            let exceedsReq = !current.isEmpty && (currentReqBytes + itemReq > config.maxRequestBytes)
            let exceedsResp = !current.isEmpty && (currentRespBytes + itemResp > config.maxResponseBytes)

            if exceedsCount || exceedsReq || exceedsResp {
                batches.append(current)
                current = []
                currentReqBytes = externalJoinEnvelopeOverheadBytes
                currentRespBytes = externalJoinEnvelopeOverheadBytes
            }

            current.append(candidate)
            currentReqBytes += itemReq
            currentRespBytes += itemResp
        }

        if !current.isEmpty {
            batches.append(current)
        }
        return batches
    }

    // MARK: - Batch Receipts Packing & 413 Auto-Halving

    /// Dynamically packs `POST /v1/e2ee/channels/external_join/receipts/batch` requests.
    static func packReceiptQueryBatches(
        _ candidates: [BatchExternalJoinPreparedCandidate],
        config: BatchExternalJoinConfig
    ) -> [[BatchExternalJoinPreparedCandidate]] {
        guard !candidates.isEmpty else { return [] }
        var batches: [[BatchExternalJoinPreparedCandidate]] = []
        var current: [BatchExternalJoinPreparedCandidate] = []
        var currentReqBytes = paginatedEnvelopeOverheadBytes
        var currentRespBytes = paginatedEnvelopeOverheadBytes

        for candidate in candidates {
            let cidBytes = conservativeJsonStringBytes(candidate.descriptor.cid.rawValue)
            let itemReq = 96 + cidBytes
            let gidB64 = base64Length(forRawBytes: min(candidate.groupId?.count ?? 0, maxExternalJoinGroupIdBytes))
            let itemResp = receiptItemFixedResponseOverheadBytes + (cidBytes * 3) + gidB64

            let exceedsCount = current.count >= config.maxItemsPerBatch
            let exceedsReq = !current.isEmpty && (currentReqBytes + itemReq > config.maxRequestBytes)
            let exceedsResp = !current.isEmpty && (currentRespBytes + itemResp > config.maxResponseBytes)

            if exceedsCount || exceedsReq || exceedsResp {
                batches.append(current)
                current = []
                currentReqBytes = paginatedEnvelopeOverheadBytes
                currentRespBytes = paginatedEnvelopeOverheadBytes
            }

            current.append(candidate)
            currentReqBytes += itemReq
            currentRespBytes += itemResp
        }

        if !current.isEmpty {
            batches.append(current)
        }
        return batches
    }

    /// Splits a batch cleanly in half on HTTP `413 Payload Too Large`.
    /// Returns `nil` when `items.count <= 1` (cannot split further without infinite recursion).
    static func splitForPayloadTooLarge<T>(_ items: [T]) -> (left: [T], right: [T])? {
        guard items.count > 1 else { return nil }
        let mid = items.count / 2
        return (Array(items[..<mid]), Array(items[mid...]))
    }
}

// MARK: - Canonical Receipt & 14-Field Rejection Validator

/// Validates inline accepted receipts (reusing B06 rules) and ALL 14 canonical fields of
/// `BatchExternalJoinRejectedReceiptPayload` before retiring a durable isolated candidate.
enum BatchExternalJoinReceiptValidator {
    static let canonicalHeadConflictReason = "head_conflict"

    /// Validates an inline accepted receipt + acceptance cursor returned by `batch_external_join`
    /// or `external_join/receipts/batch`.
    static func validateAccepted(
        receipt: InlineExternalJoinReceiptPayload?,
        acceptanceCursor: ExternalJoinAcceptanceCursorPayload?,
        candidate: BatchExternalJoinPreparedCandidate
    ) -> E2eRepository.ValidatedInlineExternalJoinAcceptance? {
        guard let receipt,
              let acceptanceCursor,
              acceptanceCursor.overlapAnchorCursor() != nil else {
            return nil
        }
        return E2eRepository.validatedInlineExternalJoinAcceptance(
            receipt: receipt,
            acceptanceCursor: acceptanceCursor,
            expectedOperationId: candidate.operationId,
            expectedCid: candidate.descriptor.cid.rawValue,
            expectedGeneration: candidate.groupGeneration,
            expectedEpoch: candidate.epoch,
            expectedGroupId: candidate.expectedGroupIdForReceipt,
            expectedCommitSha256: candidate.commitSha256,
            expectedGroupInfoSha256: candidate.groupInfoSha256
        )
    }

    /// Strictly validates ALL 14 canonical fields of `BatchExternalJoinRejectedReceiptPayload`
    /// before permitting retirement of a durable isolated External Join candidate (`B08`).
    ///
    /// Required 14 fields:
    /// 1. `version == 1`
    /// 2. `operation_id == expectedOperationId` (valid non-nil UUID)
    /// 3. `cid == expectedCid`
    /// 4. `state == "rejected"`
    /// 5. `delivery_pending == false`
    /// 6. `group_generation == expectedGeneration`
    /// 7. `epoch == expectedEpoch`
    /// 8. `group_id` matches `expectedGroupId` (canonical padded base64 or `nil` for gen 0)
    /// 9. `commit_sha256 == expectedCommitSha256`
    /// 10. `group_info_sha256 == expectedGroupInfoSha256`
    /// 11. `event_id == nil` (explicit JSON `null` key present; never non-null)
    /// 12. `acceptance_context == nil` (explicit JSON `null` key present; never non-null)
    /// 13. `rejection_reason == "head_conflict"` (non-empty canonical rejection reason)
    /// 14. `rejected_at` is a valid positive RFC3339 UTC timestamp
    static func validateRejected(
        receipt: BatchExternalJoinRejectedReceiptPayload?,
        expectedOperationId: String,
        expectedCid: String,
        expectedGeneration: UInt64,
        expectedEpoch: UInt64,
        expectedGroupId: Data?,
        expectedCommitSha256: String,
        expectedGroupInfoSha256: String
    ) -> Bool {
        guard let receipt,
              receipt.hasAllRequiredWireKeys,
              receipt.version == 1,
              !receipt.operationId.isEmpty,
              UUID(uuidString: receipt.operationId) != nil,
              receipt.operationId.lowercased() != ExternalJoinAcceptanceCursorPayload.zeroEventId,
              receipt.operationId.lowercased() == expectedOperationId.lowercased(),
              receipt.cid == expectedCid,
              receipt.state == "rejected",
              receipt.deliveryPending == false,
              receipt.groupGeneration == expectedGeneration,
              receipt.epoch == expectedEpoch,
              E2eRepository.matchesExpectedExternalJoinGroupId(
                receipt.groupId,
                expectedGroupId: expectedGroupId
              ),
              receipt.commitSha256 == expectedCommitSha256,
              receipt.groupInfoSha256 == expectedGroupInfoSha256,
              receipt.isEventIdExplicitlyNull,
              receipt.eventId == nil,
              receipt.isAcceptanceContextExplicitlyNull,
              receipt.acceptanceContext == nil,
              receipt.rejectionReason == canonicalHeadConflictReason,
              let parsedRejectedAt = ScopeSyncCursorPayload.parseRFC3339Timestamp(receipt.rejectedAt),
              parsedRejectedAt.seconds > 0,
              UInt64(parsedRejectedAt.seconds) <= ScopeSyncCursorPayload.maxValidRFC3339EpochSeconds else {
            return false
        }
        return true
    }

    static func validateRejected(
        receipt: BatchExternalJoinRejectedReceiptPayload?,
        candidate: BatchExternalJoinPreparedCandidate
    ) -> Bool {
        validateRejected(
            receipt: receipt,
            expectedOperationId: candidate.operationId,
            expectedCid: candidate.descriptor.cid.rawValue,
            expectedGeneration: candidate.groupGeneration,
            expectedEpoch: candidate.epoch,
            expectedGroupId: candidate.expectedGroupIdForReceipt,
            expectedCommitSha256: candidate.commitSha256,
            expectedGroupInfoSha256: candidate.groupInfoSha256
        )
    }
}

// MARK: - Error Classification & Fallback Signals

public enum BatchExternalJoinFallbackReason: String, Equatable, Sendable {
    case capabilityDisabled = "capability_disabled"
    case clientConfigDisabled = "client_config_disabled"
    case rolloutDisabled503 = "mls_rollout_disabled"
    case endpointUnsupported404Or405 = "endpoint_unsupported"
}

enum BatchExternalJoinErrorClassifier {
    static func extractApiError(_ error: Error) -> ErmisApiError? {
        if let direct = error as? ErmisApiError {
            return direct
        }
        if let clientError = error as? ClientError {
            return clientError.underlyingError as? ErmisApiError
        }
        return nil
    }

    static func fallbackReason(for error: Error) -> BatchExternalJoinFallbackReason? {
        guard let apiError = extractApiError(error) else { return nil }
        if apiError.httpStatusCode == 404 || apiError.httpStatusCode == 405 {
            return .endpointUnsupported404Or405
        }
        if apiError.httpStatusCode == 503 {
            let reason = apiError.reason?.lowercased() ?? ""
            let msg = apiError.message.lowercased()
            if reason == "mls_rollout_disabled" || msg.contains("mls_rollout_disabled") {
                return .rolloutDisabled503
            }
        }
        return nil
    }

    static func isPayloadTooLarge(_ error: Error) -> Bool {
        guard let apiError = extractApiError(error) else { return false }
        return apiError.httpStatusCode == 413 || apiError.reason == "payload_too_large"
    }

    static func rateLimitRetryAfterMs(_ error: Error, nowEpochSeconds: Int64) -> Int64? {
        if let retryable = error as? UnifiedSyncRetryableError, retryable.statusCode == 429 {
            if let explicit = retryable.retryAfterMs {
                return max(1_000, explicit)
            }
            return UnifiedSyncScheduler.parseRetryAfterMs(
                retryable.retryAfterHeader,
                nowEpochSeconds: nowEpochSeconds
            ) ?? 1_000
        }
        guard let apiError = extractApiError(error), apiError.httpStatusCode == 429 else {
            return nil
        }
        if let jsonSeconds = apiError.retryAfterSeconds, jsonSeconds > 0 {
            return max(1_000, Int64(min(jsonSeconds, MlsExternalCommitResyncCoordinator.maxCooldownSeconds)) * 1_000)
        }
        return UnifiedSyncScheduler.parseRetryAfterMs(
            apiError.retryAfterHeader,
            nowEpochSeconds: nowEpochSeconds
        ) ?? 1_000
    }

    static func isSessionCancelled(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case UnifiedSyncSchedulerError.sessionCancelled = error { return true }
        return false
    }

    /// Error codes guaranteed by Bellboy to have failed BEFORE reserving or mutating any DB
    /// transition (authorization/input errors).
    static let preCommitNonRetryableCodes: Set<String> = [
        "banned_from_channel",
        "have_to_accept_invite_first",
        "no_permission_in_channel",
        "not_a_member_of_channel",
        "channel_not_found",
        "channel_topic_closed",
        "non_gated_topic",
        "invalid_project_or_channel",
        "invalid_operation_id",
        "e2ee_not_enabled",
        "mls_device_unauthorized",
        "client_upgrade_required",
        "generation_mismatch",
        "operation_identity_mismatch",
        "input_error",
        "bad_request",
        "payload_too_large"
    ]
}

// MARK: - Transport & Storage Abstractions

enum BatchExternalJoinSingleReceiptOutcome: Sendable {
    case accepted(
        validation: E2eRepository.ValidatedInlineExternalJoinAcceptance,
        acceptanceCursor: ExternalJoinAcceptanceCursorPayload?
    )
    case rejectedHeadConflict
    case outcomeUnknown
    case failed(String)
}

protocol BatchExternalJoinTransport: Sendable {
    func fetchServerCapabilities() async -> ServerCapabilitiesPayload
    func fetchGroupInfoBatch(_ body: BatchGetGroupInfoRequestBody) async throws -> BatchGetGroupInfoResponseBody
    func submitBatchExternalJoin(_ body: BatchExternalJoinRequestBody) async throws -> BatchExternalJoinResponseBody
    func fetchExternalJoinReceiptsBatch(
        _ body: BatchExternalJoinReceiptsRequestBody
    ) async throws -> BatchExternalJoinReceiptsResponseBody
    func reconcileSingleExternalJoinReceipt(
        candidate: BatchExternalJoinPreparedCandidate
    ) async throws -> BatchExternalJoinSingleReceiptOutcome
    func fallbackSingleExternalJoin(
        descriptor: BatchExternalJoinChannelDescriptor,
        isForeground: Bool
    ) async throws
}

protocol BatchExternalJoinStorageAdapter: Sendable {
    func installedGeneration(for cid: ChannelId) async -> Int
    func isGroupAlreadyLoaded(cid: ChannelId) async -> Bool
    func prepareCandidate(
        descriptor: BatchExternalJoinChannelDescriptor,
        groupInfo: BatchGroupInfoItemResult
    ) async throws -> BatchExternalJoinPreparedCandidate?
    func commitAcceptedCandidate(
        candidate: BatchExternalJoinPreparedCandidate,
        validation: E2eRepository.ValidatedInlineExternalJoinAcceptance,
        acceptanceCursor: ExternalJoinAcceptanceCursorPayload?,
        isForeground: Bool,
        wsConnectedAtStart: Bool,
        wsDisconnectGenAtStart: UInt64
    ) async throws
    func retireRejectedCandidate(candidate: BatchExternalJoinPreparedCandidate) async throws
    func discardUncommittedCandidate(candidate: BatchExternalJoinPreparedCandidate) async
    func beginBulkBackgroundJoinTracking(
        cids: [ChannelId]
    ) async -> (wsConnectedAtStart: Bool, wsDisconnectGenAtStart: UInt64)
    func endBulkBackgroundJoinTracking(cids: [ChannelId]) async
    func preflightResync(for cid: ChannelId, isResyncRequested: Bool) async -> MlsExternalCommitResyncPreflight
    func acquireResyncSubmissionSlot(
        candidate: BatchExternalJoinPreparedCandidate
    ) async -> MlsExternalCommitResyncSubmissionGate
    func recordResyncStarted(candidate: BatchExternalJoinPreparedCandidate) async
    func recordResyncCooldownExceeded(
        candidate: BatchExternalJoinPreparedCandidate,
        retryAfterSeconds: UInt64
    ) async -> MlsExternalCommitResyncRecordResult
    func recordResyncAttemptRejected(
        candidate: BatchExternalJoinPreparedCandidate,
        reason: String
    ) async -> MlsExternalCommitResyncRecordResult
    func finalizeFailedResyncSubmission(
        candidate: BatchExternalJoinPreparedCandidate
    ) async -> MlsExternalCommitResyncRecordResult
    func recordResyncAccepted(candidate: BatchExternalJoinPreparedCandidate) async
    func recordResyncLostResponseRecovered(candidate: BatchExternalJoinPreparedCandidate) async
}

extension BatchExternalJoinStorageAdapter {
    func preflightResync(for cid: ChannelId, isResyncRequested: Bool) async -> MlsExternalCommitResyncPreflight {
        .allowed(currentAttempts: 0)
    }

    func acquireResyncSubmissionSlot(
        candidate: BatchExternalJoinPreparedCandidate
    ) async -> MlsExternalCommitResyncSubmissionGate {
        .allowed(attemptCount: 0)
    }

    func recordResyncStarted(candidate: BatchExternalJoinPreparedCandidate) async {}

    func recordResyncCooldownExceeded(
        candidate: BatchExternalJoinPreparedCandidate,
        retryAfterSeconds: UInt64
    ) async -> MlsExternalCommitResyncRecordResult {
        MlsExternalCommitResyncRecordResult(
            attemptCount: 1,
            isDegradedNeedsUserRetry: false,
            retryAfterSeconds: retryAfterSeconds
        )
    }

    func recordResyncAttemptRejected(
        candidate: BatchExternalJoinPreparedCandidate,
        reason: String
    ) async -> MlsExternalCommitResyncRecordResult {
        MlsExternalCommitResyncRecordResult(
            attemptCount: 0,
            isDegradedNeedsUserRetry: false,
            retryAfterSeconds: nil
        )
    }

    func finalizeFailedResyncSubmission(
        candidate: BatchExternalJoinPreparedCandidate
    ) async -> MlsExternalCommitResyncRecordResult {
        MlsExternalCommitResyncRecordResult(
            attemptCount: 0,
            isDegradedNeedsUserRetry: false,
            retryAfterSeconds: nil
        )
    }

    func recordResyncAccepted(candidate: BatchExternalJoinPreparedCandidate) async {}

    func recordResyncLostResponseRecovered(candidate: BatchExternalJoinPreparedCandidate) async {}
}

// MARK: - Run Outcomes & Diagnostics (Zero PII)

public enum BatchExternalJoinChannelOutcome: Equatable, Sendable {
    case accepted
    case alreadyLoaded
    case fellBackToSingle
    case cooldownDeferred(retryAfterSeconds: UInt64)
    case degradedNeedsUserRetry(attemptCount: Int)
    case failedNonRetryable(code: String)
    case failedRetryExhausted(code: String)
    case failedTamperedReceipt
    case failedTransportOrStorage(code: String)
    case cancelled
}

public struct BatchExternalJoinRunReport: Equatable, Sendable {
    public let usedBatchMode: Bool
    public let fallbackReason: BatchExternalJoinFallbackReason?
    public let foregroundCids: [String]
    public let backgroundCids: [String]
    public let outcomesByCid: [String: BatchExternalJoinChannelOutcome]
    public let batchGroupInfoRequests: Int
    public let batchExternalJoinRequests: Int
    public let batchReceiptRequests: Int
    public let singleReceiptFallbackCount: Int
    public let singleExternalJoinFallbackCount: Int
    public let split413Count: Int
    public let retryRoundsExecuted: Int
    public let streamingPersistBatchCount: Int
}

// MARK: - BatchExternalJoinCoordinator Actor

/// Orchestrates DEC084 Batch External Join (`B08`) on top of `UnifiedSyncScheduler` (`B07`),
/// inline canonical receipts (`B06`), `#12-audit` post-join safety, and `CP05_5` telemetry.
actor BatchExternalJoinCoordinator {
    typealias SleepMsProvider = @Sendable (Int64) async throws -> Void
    typealias ClockMsProvider = @Sendable () -> Int64
    typealias WallClockSecondsProvider = @Sendable () -> Int64

    let config: BatchExternalJoinConfig
    private let transport: BatchExternalJoinTransport
    private let storage: BatchExternalJoinStorageAdapter
    private let scheduler: UnifiedSyncScheduler
    private let telemetry: SyncStartupTelemetry?
    private let sleepMs: SleepMsProvider
    private let clockMs: ClockMsProvider
    private let wallClockSeconds: WallClockSecondsProvider

    private struct BatchMetrics {
        var batchGroupInfoRequests = 0
        var batchExternalJoinRequests = 0
        var batchReceiptRequests = 0
        var singleReceiptFallbackCount = 0
        var singleExternalJoinFallbackCount = 0
        var split413Count = 0
        var retryRoundsExecuted = 0
        var streamingPersistBatchCount = 0
        var fallbackReason: BatchExternalJoinFallbackReason?
        var outcomes: [String: BatchExternalJoinChannelOutcome] = [:]
    }

    init(
        config: BatchExternalJoinConfig = .automatic(),
        transport: BatchExternalJoinTransport,
        storage: BatchExternalJoinStorageAdapter,
        scheduler: UnifiedSyncScheduler,
        telemetry: SyncStartupTelemetry? = nil,
        sleepMs: @escaping SleepMsProvider = { ms in
            let clamped = max(0, ms)
            guard clamped > 0 else { return }
            try await Task.sleep(nanoseconds: UInt64(clamped) * 1_000_000)
        },
        clockMs: @escaping ClockMsProvider = { Int64(ProcessInfo.processInfo.systemUptime * 1_000.0) },
        wallClockSeconds: @escaping WallClockSecondsProvider = { Int64(Date().timeIntervalSince1970) }
    ) {
        self.config = config
        self.transport = transport
        self.storage = storage
        self.scheduler = scheduler
        self.telemetry = telemetry
        self.sleepMs = sleepMs
        self.clockMs = clockMs
        self.wallClockSeconds = wallClockSeconds
    }

    // MARK: - Startup Overlap (Spec §4.1 & Contract §3.3)

    /// Overlaps native OpenMLS provider initialization concurrently with `channel_query` using
    /// Swift structured concurrency (`async let`) so non-join startup latency is pipelined rather
    /// than awaited sequentially, while recording overlapping `CP05_5` `.wasmOrNativeInit` and
    /// `.channelQuery` spans.
    static func overlapProviderInitAndChannelQuery<ChannelQueryResult>(
        telemetry: SyncStartupTelemetry? = nil,
        initializeProvider: @escaping @Sendable () async throws -> Void,
        fetchChannelQuery: @escaping @Sendable () async throws -> ChannelQueryResult
    ) async throws -> ChannelQueryResult {
        async let providerTask: Void = {
            let span = telemetry?.beginStartupPhase(.wasmOrNativeInit)
            defer { span?.end() }
            try await initializeProvider()
        }()
        async let queryTask: ChannelQueryResult = {
            let span = telemetry?.beginStartupPhase(.channelQuery)
            defer { span?.end() }
            return try await fetchChannelQuery()
        }()
        let (_, queryResult) = try await (providerTask, queryTask)
        return queryResult
    }

    // MARK: - Main Execution Entry Point

    /// Executes the full B08 pipeline:
    /// 1. Capability gate check (`capabilities.features.batchExternalJoin == true`).
    /// 2. Foreground-First Split (`P0` Reserved Foreground Slots for active/top 1–3 channels,
    ///    `P3` Batch External Join for background channels in Parent -> Gated Topic waves).
    /// 3. Dynamic item + byte-budget packing, server pagination (`truncated_by_byte_budget` +
    ///    `next_offset`), `413` auto-halving, streaming per-batch commit pipelining, selective
    ///    `retryable == true` retries, unknown-outcome `receipts/batch` recovery, and clean
    ///    single-channel fallback on `503 mls_rollout_disabled` / `404` / `405`.
    func execute(
        channels: [BatchExternalJoinChannelDescriptor],
        explicitForegroundCids: Set<String> = [],
        autoSelectTopForeground: Bool = true
    ) async -> BatchExternalJoinRunReport {
        let orderedInput = BatchExternalJoinPackager.orderParentBeforeGatedTopics(channels)
        guard !orderedInput.isEmpty else {
            return BatchExternalJoinRunReport(
                usedBatchMode: false,
                fallbackReason: nil,
                foregroundCids: [],
                backgroundCids: [],
                outcomesByCid: [:],
                batchGroupInfoRequests: 0,
                batchExternalJoinRequests: 0,
                batchReceiptRequests: 0,
                singleReceiptFallbackCount: 0,
                singleExternalJoinFallbackCount: 0,
                split413Count: 0,
                retryRoundsExecuted: 0,
                streamingPersistBatchCount: 0
            )
        }

        var metrics = BatchMetrics()
        let startEpoch = await scheduler.currentSessionEpoch

        // 1. Capability Gate & Client Kill-Switch Check.
        if !config.clientFeatureEnabled {
            metrics.fallbackReason = .clientConfigDisabled
            await runSingleChannelFallback(
                orderedInput,
                explicitForegroundCids: explicitForegroundCids,
                startEpoch: startEpoch,
                metrics: &metrics
            )
            return makeReport(usedBatchMode: false, foreground: [], background: orderedInput, metrics: metrics)
        }

        let capabilities = await transport.fetchServerCapabilities()
        guard capabilities.features.batchExternalJoin else {
            metrics.fallbackReason = .capabilityDisabled
            await runSingleChannelFallback(
                orderedInput,
                explicitForegroundCids: explicitForegroundCids,
                startEpoch: startEpoch,
                metrics: &metrics
            )
            return makeReport(usedBatchMode: false, foreground: [], background: orderedInput, metrics: metrics)
        }

        // 2. Foreground-First Split (`P0` Reserved Foreground Slots vs `P3` Background Batch).
        let split = BatchExternalJoinPackager.splitForegroundAndBackground(
            orderedInput,
            explicitForegroundCids: explicitForegroundCids,
            foregroundPriorityLimit: config.foregroundPriorityLimit,
            autoSelectTopForeground: autoSelectTopForeground
        )

        // Launch foreground P0 channels and background P3 batch waves concurrently so P0
        // immediately preempts P3 via UnifiedSyncScheduler's Reserved Foreground Slots.
        async let fgOutcomes = executeForegroundChannels(split.foreground, startEpoch: startEpoch)
        let bgReportMetrics = await executeBackgroundWaves(
            split.background,
            startEpoch: startEpoch,
            initialMetrics: metrics
        )
        let resolvedFg = await fgOutcomes

        var finalMetrics = bgReportMetrics
        for (cid, outcome) in resolvedFg.outcomes {
            finalMetrics.outcomes[cid] = outcome
        }
        finalMetrics.singleExternalJoinFallbackCount += resolvedFg.singleFallbacks

        return makeReport(
            usedBatchMode: true,
            foreground: split.foreground,
            background: split.background,
            metrics: finalMetrics
        )
    }

    // MARK: - P0 Foreground Execution

    private func executeForegroundChannels(
        _ channels: [BatchExternalJoinChannelDescriptor],
        startEpoch: UInt64
    ) async -> (outcomes: [String: BatchExternalJoinChannelOutcome], singleFallbacks: Int) {
        guard !channels.isEmpty else { return ([:], 0) }
        var outcomes: [String: BatchExternalJoinChannelOutcome] = [:]
        var singleFallbacks = 0

        await withTaskGroup(of: (String, BatchExternalJoinChannelOutcome, Int).self) { group in
            for descriptor in channels {
                group.addTask { [scheduler, storage, transport, telemetry] in
                    let cidRaw = descriptor.cid.rawValue
                    let currentEpoch = await scheduler.currentSessionEpoch
                    guard currentEpoch == startEpoch else {
                        return (cidRaw, .cancelled, 0)
                    }
                    if !descriptor.replaceRetainedGroup, await storage.isGroupAlreadyLoaded(cid: descriptor.cid) {
                        telemetry?.markStartupMilestone(.firstChannelReady)
                        return (cidRaw, .alreadyLoaded, 0)
                    }
                    do {
                        _ = try await scheduler.promoteChannelReadiness(
                            cid: cidRaw,
                            trigger: .sendBlocked,
                            syncKind: .e2eeScopeSync,
                            cursorKey: "fg_external_join:\(cidRaw)"
                        ) { _ in
                            try await transport.fallbackSingleExternalJoin(
                                descriptor: descriptor,
                                isForeground: true
                            )
                            return SyncExecutionResult(returnedEvents: 0, httpStatus: 200)
                        }
                        telemetry?.markStartupMilestone(.firstChannelReady)
                        return (cidRaw, .accepted, 1)
                    } catch {
                        if BatchExternalJoinErrorClassifier.isSessionCancelled(error) {
                            return (cidRaw, .cancelled, 0)
                        }
                        if let budgetError = error as? ExternalJoinResyncBudgetExhaustedError {
                            return (cidRaw, .degradedNeedsUserRetry(attemptCount: budgetError.attemptCount), 1)
                        }
                        if let cooldownError = error as? ExternalJoinResyncCooldownError {
                            if cooldownError.isDegradedNeedsUserRetry {
                                return (cidRaw, .degradedNeedsUserRetry(attemptCount: cooldownError.attemptCount), 1)
                            }
                            return (cidRaw, .cooldownDeferred(retryAfterSeconds: cooldownError.retryAfterSeconds), 1)
                        }
                        return (cidRaw, .failedTransportOrStorage(code: "foreground_join_failed"), 1)
                    }
                }
            }

            for await (cidRaw, outcome, fallbackInc) in group {
                outcomes[cidRaw] = outcome
                singleFallbacks += fallbackInc
            }
        }

        return (outcomes, singleFallbacks)
    }

    // MARK: - P3 Background Parent -> Gated Topic Waves

    private func executeBackgroundWaves(
        _ background: [BatchExternalJoinChannelDescriptor],
        startEpoch: UInt64,
        initialMetrics: BatchMetrics
    ) async -> BatchMetrics {
        var metrics = initialMetrics
        guard !background.isEmpty else { return metrics }

        let waves = BatchExternalJoinPackager.partitionDependencyWaves(background)
        var remainingForSingleFallback: [BatchExternalJoinChannelDescriptor] = []

        for (waveIndex, waveChannels) in waves.enumerated() {
            guard await isSessionActive(startEpoch: startEpoch) else {
                for ch in waveChannels where metrics.outcomes[ch.cid.rawValue] == nil {
                    metrics.outcomes[ch.cid.rawValue] = .cancelled
                }
                continue
            }

            if metrics.fallbackReason != nil {
                remainingForSingleFallback.append(contentsOf: waveChannels)
                continue
            }

            let pendingInWave = await filterUnloadedChannels(waveChannels, metrics: &metrics)
            guard !pendingInWave.isEmpty else { continue }

            let fallbackTriggered = await executeWaveWithSelectiveRetries(
                waveIndex: waveIndex,
                initialChannels: pendingInWave,
                startEpoch: startEpoch,
                metrics: &metrics
            )
            if fallbackTriggered {
                let unsettled = pendingInWave.filter {
                    let outcome = metrics.outcomes[$0.cid.rawValue]
                    return outcome == nil
                }
                remainingForSingleFallback.append(contentsOf: unsettled)
            }
        }

        if !remainingForSingleFallback.isEmpty {
            await runSingleChannelFallback(
                remainingForSingleFallback,
                explicitForegroundCids: [],
                startEpoch: startEpoch,
                metrics: &metrics
            )
        }

        return metrics
    }

    private func filterUnloadedChannels(
        _ channels: [BatchExternalJoinChannelDescriptor],
        metrics: inout BatchMetrics
    ) async -> [BatchExternalJoinChannelDescriptor] {
        var unloaded: [BatchExternalJoinChannelDescriptor] = []
        unloaded.reserveCapacity(channels.count)
        for ch in channels {
            if !ch.replaceRetainedGroup, await storage.isGroupAlreadyLoaded(cid: ch.cid) {
                metrics.outcomes[ch.cid.rawValue] = .alreadyLoaded
                continue
            }
            switch await storage.preflightResync(for: ch.cid, isResyncRequested: ch.replaceRetainedGroup) {
            case .allowed:
                unloaded.append(ch)
            case .cooldownActive(let retryAfterSeconds, _):
                metrics.outcomes[ch.cid.rawValue] = .cooldownDeferred(retryAfterSeconds: retryAfterSeconds)
            case .degradedNeedsUserRetry(let attemptCount):
                metrics.outcomes[ch.cid.rawValue] = .degradedNeedsUserRetry(attemptCount: attemptCount)
            }
        }
        return unloaded
    }

    private func executeWaveWithSelectiveRetries(
        waveIndex: Int,
        initialChannels: [BatchExternalJoinChannelDescriptor],
        startEpoch: UInt64,
        metrics: inout BatchMetrics
    ) async -> Bool {
        var activeRoundChannels = initialChannels
        let descriptorByCid = Dictionary(uniqueKeysWithValues: initialChannels.map { ($0.cid.rawValue, $0) })

        for round in 0...config.maxRetryRounds {
            guard !activeRoundChannels.isEmpty else { break }
            guard await isSessionActive(startEpoch: startEpoch) else {
                for ch in activeRoundChannels where metrics.outcomes[ch.cid.rawValue] == nil {
                    metrics.outcomes[ch.cid.rawValue] = .cancelled
                }
                return false
            }

            if round > 0 {
                // B09-PARITY-06: Recheck per-channel resync budget & cooldown BEFORE fetching
                // fresh GroupInfo or staging any replacement commit in retry rounds.
                var permittedInRound: [BatchExternalJoinChannelDescriptor] = []
                permittedInRound.reserveCapacity(activeRoundChannels.count)
                for ch in activeRoundChannels {
                    switch await storage.preflightResync(for: ch.cid, isResyncRequested: ch.replaceRetainedGroup) {
                    case .allowed:
                        permittedInRound.append(ch)
                    case .cooldownActive(let retryAfterSeconds, _):
                        metrics.outcomes[ch.cid.rawValue] = .cooldownDeferred(retryAfterSeconds: retryAfterSeconds)
                    case .degradedNeedsUserRetry(let attemptCount):
                        metrics.outcomes[ch.cid.rawValue] = .degradedNeedsUserRetry(attemptCount: attemptCount)
                    }
                }
                activeRoundChannels = permittedInRound
                guard !activeRoundChannels.isEmpty else { break }
                metrics.retryRoundsExecuted += 1
            }

            // Step A: Fetch GroupInfo in dynamically bounded batches with server pagination.
            let giBatches = BatchExternalJoinPackager.packGroupInfoBatches(activeRoundChannels, config: config)
            var freshGiByCid: [String: BatchGroupInfoItemResult] = [:]
            var retryableNextRoundCids: [String] = []
            var singleFallbackDescriptors: [BatchExternalJoinChannelDescriptor] = []

            for (batchIndex, giBatch) in giBatches.enumerated() {
                guard await isSessionActive(startEpoch: startEpoch) else {
                    for ch in activeRoundChannels where metrics.outcomes[ch.cid.rawValue] == nil {
                        metrics.outcomes[ch.cid.rawValue] = .cancelled
                    }
                    return false
                }

                await waitForCircuitBreakerIfOpen(startEpoch: startEpoch)

                do {
                    let giItems = try await fetchGroupInfoBatchPaginated(
                        descriptors: giBatch,
                        waveIndex: waveIndex,
                        batchIndex: batchIndex,
                        round: round,
                        startEpoch: startEpoch,
                        metrics: &metrics
                    )
                    var seenReturnedCids = Set<String>()
                    for item in giItems {
                        seenReturnedCids.insert(item.cid)
                        guard let descriptor = descriptorByCid[item.cid] else { continue }
                        if item.status == "ok" {
                            if item.isStale == true {
                                if round < config.maxRetryRounds {
                                    retryableNextRoundCids.append(item.cid)
                                } else {
                                    metrics.outcomes[item.cid] = .failedRetryExhausted(code: "group_info_stale")
                                }
                                continue
                            }
                            let installedGen = await storage.installedGeneration(for: descriptor.cid)
                            guard item.isValidExternalJoinIdentity(installedGeneration: installedGen) else {
                                metrics.outcomes[item.cid] = .failedNonRetryable(code: "invalid_group_info_identity")
                                continue
                            }
                            if descriptor.requiresActiveMemberRecovery && !item.authorizesActiveMemberRecovery {
                                metrics.outcomes[item.cid] = .failedNonRetryable(code: "missing_active_member_recovery")
                                continue
                            }
                            freshGiByCid[item.cid] = item
                        } else {
                            let code = item.errorCode ?? "group_info_error"
                            if code == "response_byte_budget_exceeded" {
                                singleFallbackDescriptors.append(descriptor)
                            } else if item.retryable == true {
                                if round < config.maxRetryRounds {
                                    retryableNextRoundCids.append(item.cid)
                                } else {
                                    metrics.outcomes[item.cid] = .failedRetryExhausted(code: code)
                                }
                            } else {
                                // Non-retryable (e.g. have_to_accept_invite_first, banned_from_channel): 0 retries!
                                metrics.outcomes[item.cid] = .failedNonRetryable(code: code)
                            }
                        }
                    }

                    // Any requested channel omitted by server -> treat as retryable within round budget.
                    for requested in giBatch where !seenReturnedCids.contains(requested.cid.rawValue) {
                        if round < config.maxRetryRounds {
                            retryableNextRoundCids.append(requested.cid.rawValue)
                        } else {
                            metrics.outcomes[requested.cid.rawValue] = .failedRetryExhausted(code: "group_info_omitted")
                        }
                    }
                } catch {
                    if let reason = BatchExternalJoinErrorClassifier.fallbackReason(for: error) {
                        metrics.fallbackReason = reason
                        return true
                    }
                    if BatchExternalJoinErrorClassifier.isSessionCancelled(error) {
                        for ch in activeRoundChannels where metrics.outcomes[ch.cid.rawValue] == nil {
                            metrics.outcomes[ch.cid.rawValue] = .cancelled
                        }
                        return false
                    }
                    // Transient transport/5xx error on GI batch -> retry remaining in next round.
                    for ch in giBatch where metrics.outcomes[ch.cid.rawValue] == nil {
                        if round < config.maxRetryRounds {
                            retryableNextRoundCids.append(ch.cid.rawValue)
                        } else {
                            metrics.outcomes[ch.cid.rawValue] = .failedRetryExhausted(code: "group_info_batch_failed")
                        }
                    }
                }
            }

            // Channels whose single GI exceeded server batch response budget fall back to single GET/POST.
            if !singleFallbackDescriptors.isEmpty {
                await runSingleChannelFallback(
                    singleFallbackDescriptors,
                    explicitForegroundCids: [],
                    startEpoch: startEpoch,
                    metrics: &metrics
                )
            }

            // Step B: Prepare Local Isolated External Commit Candidates for fresh GI entries.
            var preparedCandidates: [BatchExternalJoinPreparedCandidate] = []
            preparedCandidates.reserveCapacity(freshGiByCid.count)
            for descriptor in activeRoundChannels {
                let cidRaw = descriptor.cid.rawValue
                guard let gi = freshGiByCid[cidRaw] else { continue }
                guard await isSessionActive(startEpoch: startEpoch) else {
                    metrics.outcomes[cidRaw] = .cancelled
                    continue
                }
                do {
                    if let candidate = try await storage.prepareCandidate(descriptor: descriptor, groupInfo: gi) {
                        if candidate.isResync || candidate.descriptor.replaceRetainedGroup {
                            switch await storage.preflightResync(for: descriptor.cid, isResyncRequested: true) {
                            case .allowed:
                                await storage.recordResyncStarted(candidate: candidate)
                            case .cooldownActive(let retryAfterSeconds, _):
                                await storage.discardUncommittedCandidate(candidate: candidate)
                                metrics.outcomes[cidRaw] = .cooldownDeferred(retryAfterSeconds: retryAfterSeconds)
                                continue
                            case .degradedNeedsUserRetry(let attemptCount):
                                await storage.discardUncommittedCandidate(candidate: candidate)
                                metrics.outcomes[cidRaw] = .degradedNeedsUserRetry(attemptCount: attemptCount)
                                continue
                            }
                        }
                        preparedCandidates.append(candidate)
                    } else {
                        // Welcome won race while preparing candidate.
                        metrics.outcomes[cidRaw] = .alreadyLoaded
                    }
                } catch {
                    metrics.outcomes[cidRaw] = .failedTransportOrStorage(code: "prepare_candidate_failed")
                }
            }

            // Step C: Dynamically pack prepared candidates & run Streaming Persist pipeline!
            let joinBatches = BatchExternalJoinPackager.packExternalJoinBatches(
                preparedCandidates,
                config: config
            )

            // Streaming Persist: commit Batch k's validated inline receipts concurrently while
            // Batch k+1 is being dispatched over the network!
            var streamingPersistTasks: [Task<BatchSettlementDelta, Never>] = []
            var rollbackTriggeredDuringJoin = false

            for (batchIndex, joinBatch) in joinBatches.enumerated() {
                guard await isSessionActive(startEpoch: startEpoch) else {
                    for candidate in joinBatch {
                        metrics.outcomes[candidate.descriptor.cid.rawValue] = .cancelled
                    }
                    break
                }

                await waitForCircuitBreakerIfOpen(startEpoch: startEpoch)

                let tracking = await storage.beginBulkBackgroundJoinTracking(
                    cids: joinBatch.map(\.descriptor.cid)
                )

                let dispatchOutcome = await dispatchExternalJoinBatchWithSplitting(
                    candidates: joinBatch,
                    waveIndex: waveIndex,
                    batchIndex: batchIndex,
                    round: round,
                    startEpoch: startEpoch,
                    metrics: &metrics
                )

                switch dispatchOutcome {
                case .rolloutFallback(let reason):
                    await storage.endBulkBackgroundJoinTracking(cids: joinBatch.map(\.descriptor.cid))
                    for candidate in joinBatch {
                        await storage.discardUncommittedCandidate(candidate: candidate)
                    }
                    metrics.fallbackReason = reason
                    rollbackTriggeredDuringJoin = true

                case .cancelled:
                    await storage.endBulkBackgroundJoinTracking(cids: joinBatch.map(\.descriptor.cid))
                    for candidate in joinBatch {
                        metrics.outcomes[candidate.descriptor.cid.rawValue] = .cancelled
                    }

                case .completed(let itemResults, let unknownCandidates, let dispatchedCandidates):
                    // Immediately launch streaming persistence for this batch's inline results
                    // WITHOUT blocking dispatch of the next batch!
                    let storageAdapter = self.storage
                    let coordinatorTransport = self.transport
                    let coordinatorScheduler = self.scheduler
                    let coordinatorConfig = self.config
                    let coordinatorTelemetry = self.telemetry
                    let batchCids = joinBatch.map(\.descriptor.cid)
                    let isFinalRound = round >= config.maxRetryRounds

                    if !itemResults.isEmpty {
                        metrics.streamingPersistBatchCount += 1
                    }

                    let persistTask = Task<BatchSettlementDelta, Never> {
                        var delta = BatchSettlementDelta()
                        let candidateByCid = Dictionary(
                            uniqueKeysWithValues: dispatchedCandidates.map { ($0.descriptor.cid.rawValue, $0) }
                        )
                        var processedCids = Set<String>()

                        for result in itemResults {
                            guard let candidate = candidateByCid[result.cid] else { continue }
                            processedCids.insert(result.cid)
                            let currentEpoch = await coordinatorScheduler.currentSessionEpoch
                            guard currentEpoch == startEpoch else {
                                delta.outcomes[result.cid] = .cancelled
                                continue
                            }

                            if result.status == "accepted" {
                                if let validated = BatchExternalJoinReceiptValidator.validateAccepted(
                                    receipt: result.externalJoinReceipt,
                                    acceptanceCursor: result.acceptanceCursor,
                                    candidate: candidate
                                ) {
                                    do {
                                        try await storageAdapter.commitAcceptedCandidate(
                                            candidate: candidate,
                                            validation: validated,
                                            acceptanceCursor: result.acceptanceCursor,
                                            isForeground: false,
                                            wsConnectedAtStart: tracking.wsConnectedAtStart,
                                            wsDisconnectGenAtStart: tracking.wsDisconnectGenAtStart
                                        )
                                        if candidate.isResync || candidate.descriptor.replaceRetainedGroup {
                                            await storageAdapter.recordResyncAccepted(candidate: candidate)
                                        }
                                        // 0 GET /receipt polling on happy path!
                                        delta.outcomes[result.cid] = .accepted
                                    } catch {
                                        delta.outcomes[result.cid] = .failedTransportOrStorage(code: "commit_failed")
                                    }
                                } else {
                                    // Tampered/incomplete inline accepted receipt -> NEVER commit blindly;
                                    // reconcile via receipts/batch or single GET /receipt!
                                    delta.needsUnknownReconciliation.append(candidate)
                                }
                            } else {
                                // status == "error"
                                let code = result.errorCode ?? "batch_external_join_error"
                                if code == MlsExternalCommitResyncCoordinator.resyncCooldownExceededReason {
                                    // B09: Bellboy rejected this item BEFORE mutating DB due to
                                    // resync cooldown. Discard uncommitted candidate, respect
                                    // retry_after_seconds, enforce local retry budget, and NEVER
                                    // fail or delay sibling channels in the batch!
                                    await storageAdapter.discardUncommittedCandidate(candidate: candidate)
                                    let retryAfter = MlsExternalCommitResyncCoordinator.clampedCooldownSeconds(
                                        result.retryAfterSeconds
                                    )
                                    let recorded = await storageAdapter.recordResyncCooldownExceeded(
                                        candidate: candidate,
                                        retryAfterSeconds: retryAfter
                                    )
                                    if recorded.isDegradedNeedsUserRetry {
                                        delta.outcomes[result.cid] = .degradedNeedsUserRetry(
                                            attemptCount: recorded.attemptCount
                                        )
                                    } else {
                                        delta.outcomes[result.cid] = .cooldownDeferred(
                                            retryAfterSeconds: retryAfter
                                        )
                                    }
                                } else if let rejected = result.rejectedReceipt {
                                    if BatchExternalJoinReceiptValidator.validateRejected(
                                        receipt: rejected,
                                        candidate: candidate
                                    ) {
                                        do {
                                            try await storageAdapter.retireRejectedCandidate(candidate: candidate)
                                            if candidate.isResync || candidate.descriptor.replaceRetainedGroup {
                                                let recorded = await storageAdapter.recordResyncAttemptRejected(
                                                    candidate: candidate,
                                                    reason: code
                                                )
                                                if recorded.isDegradedNeedsUserRetry {
                                                    delta.outcomes[result.cid] = .degradedNeedsUserRetry(
                                                        attemptCount: recorded.attemptCount
                                                    )
                                                    continue
                                                }
                                            }
                                            if result.retryable == true {
                                                if !isFinalRound {
                                                    delta.retryableCids.append(result.cid)
                                                } else {
                                                    delta.outcomes[result.cid] = .failedRetryExhausted(code: code)
                                                }
                                            } else {
                                                delta.outcomes[result.cid] = .failedNonRetryable(code: code)
                                            }
                                        } catch {
                                            delta.outcomes[result.cid] = .failedTransportOrStorage(code: "retire_failed")
                                        }
                                    } else {
                                        // Tampered rejected_receipt -> DO NOT retire durable candidate!
                                        delta.outcomes[result.cid] = .failedTamperedReceipt
                                    }
                                } else if code == "mls_transition_pending" {
                                    delta.needsUnknownReconciliation.append(candidate)
                                } else if result.retryable == false
                                    || BatchExternalJoinErrorClassifier.preCommitNonRetryableCodes.contains(code) {
                                    await storageAdapter.discardUncommittedCandidate(candidate: candidate)
                                    delta.outcomes[result.cid] = .failedNonRetryable(code: code)
                                } else {
                                    // Retryable error without canonical rejected_receipt -> reconcile
                                    // via receipts/batch before deciding whether to retry!
                                    delta.needsUnknownReconciliation.append(candidate)
                                }
                            }
                        }

                        // Any candidate in an unknown/timed-out sub-batch or omitted from response
                        // MUST reconcile via receipts/batch before deciding retry!
                        var unknownByCid: [String: BatchExternalJoinPreparedCandidate] = [:]
                        for c in unknownCandidates {
                            unknownByCid[c.descriptor.cid.rawValue] = c
                        }
                        for c in dispatchedCandidates where !processedCids.contains(c.descriptor.cid.rawValue) {
                            unknownByCid[c.descriptor.cid.rawValue] = c
                        }
                        for c in delta.needsUnknownReconciliation {
                            unknownByCid[c.descriptor.cid.rawValue] = c
                        }
                        delta.needsUnknownReconciliation = Array(unknownByCid.values)
                            .sorted { $0.descriptor.cid.rawValue < $1.descriptor.cid.rawValue }

                        await storageAdapter.endBulkBackgroundJoinTracking(cids: batchCids)
                        _ = (coordinatorTransport, coordinatorConfig, coordinatorTelemetry)
                        return delta
                    }
                    streamingPersistTasks.append(persistTask)
                }

                if rollbackTriggeredDuringJoin {
                    break
                }
            }

            // Await all pipelined streaming persist tasks for this round and collect unknown-outcome
            // candidates + selective retry CIDs.
            var unknownToReconcile: [BatchExternalJoinPreparedCandidate] = []
            for task in streamingPersistTasks {
                let delta = await task.value
                for (cid, outcome) in delta.outcomes {
                    metrics.outcomes[cid] = outcome
                }
                retryableNextRoundCids.append(contentsOf: delta.retryableCids)
                unknownToReconcile.append(contentsOf: delta.needsUnknownReconciliation)
            }

            // Step D: Unknown-outcome / timeout reconciliation via `POST /external_join/receipts/batch`
            // (with single `GET /receipt` fallback on `single_receipt_reconciliation_required`).
            if !unknownToReconcile.isEmpty && !rollbackTriggeredDuringJoin {
                let reconciled = await reconcileUnknownCandidates(
                    unknownToReconcile,
                    waveIndex: waveIndex,
                    round: round,
                    startEpoch: startEpoch,
                    metrics: &metrics
                )
                retryableNextRoundCids.append(contentsOf: reconciled.retryableFreshGiCids)
                if !reconciled.resubmitNotFoundCandidates.isEmpty {
                    let resubmitted = await resubmitNotFoundCandidates(
                        reconciled.resubmitNotFoundCandidates,
                        waveIndex: waveIndex,
                        round: round,
                        startEpoch: startEpoch,
                        metrics: &metrics
                    )
                    retryableNextRoundCids.append(contentsOf: resubmitted)
                }
            }

            if rollbackTriggeredDuringJoin {
                return true
            }

            // Step E: Build next selective retry round ONLY for `retryable == true` CIDs that are
            // NOT already accepted or terminally failed (0 rejoin on accepted items!).
            let uniqueRetryCids = Array(Set(retryableNextRoundCids)).filter { cid in
                metrics.outcomes[cid] == nil
            }
            activeRoundChannels = BatchExternalJoinPackager.orderParentBeforeGatedTopics(
                uniqueRetryCids.compactMap { descriptorByCid[$0] }
            )
        }

        return false
    }

    // MARK: - Paginated GroupInfo Batch Fetch

    private func fetchGroupInfoBatchPaginated(
        descriptors: [BatchExternalJoinChannelDescriptor],
        waveIndex: Int,
        batchIndex: Int,
        round: Int,
        startEpoch: UInt64,
        metrics: inout BatchMetrics
    ) async throws -> [BatchGroupInfoItemResult] {
        var accumulated: [BatchGroupInfoItemResult] = []
        var queue: [[BatchExternalJoinChannelDescriptor]] = [descriptors]
        var pageSeq = 0

        while !queue.isEmpty {
            let slice = queue.removeFirst()
            guard !slice.isEmpty else { continue }
            guard await isSessionActive(startEpoch: startEpoch) else {
                throw UnifiedSyncSchedulerError.sessionCancelled(reason: "session_epoch_changed", epoch: startEpoch)
            }

            let reqBody = BatchGetGroupInfoRequestBody(
                channels: slice.map { BatchGroupInfoChannelRequest(cid: $0.cid.rawValue, projectId: $0.projectId) }
            )
            pageSeq += 1

            let job = SyncJobRequest(
                syncKind: .e2eeScopeSync,
                trigger: .coldLogin,
                priority: .p3Low,
                scopes: slice.map(\.cid.rawValue),
                cursorKey: "b08:gi:w\(waveIndex):b\(batchIndex):r\(round):p\(pageSeq)",
                batchable: false,
                isForeground: false,
                maxRetriesOverride: 0
            )

            let giSpan = telemetry?.beginStartupPhase(.groupInfo)
            metrics.batchGroupInfoRequests += 1
            let response: BatchGetGroupInfoResponseBody
            do {
                let outcome = try await scheduler.schedule(job) { [transport] _ in
                    let resp = try await transport.fetchGroupInfoBatch(reqBody)
                    return SyncExecutionResult(
                        returnedEvents: resp.results.count,
                        httpStatus: 200,
                        hasMore: false,
                        payload: AnySendableBox(resp)
                    )
                }
                giSpan?.end()
                guard let decoded = outcome.payload?.typed(as: BatchGetGroupInfoResponseBody.self) else {
                    throw ClientError.Unexpected("missing_batch_group_info_payload")
                }
                response = decoded
            } catch {
                giSpan?.end()
                if BatchExternalJoinErrorClassifier.isPayloadTooLarge(error),
                   let split = BatchExternalJoinPackager.splitForPayloadTooLarge(slice) {
                    metrics.split413Count += 1
                    queue.insert(split.right, at: 0)
                    queue.insert(split.left, at: 0)
                    continue
                }
                throw error
            }

            accumulated.append(contentsOf: response.results)

            if response.truncatedByByteBudget {
                if let nextOffset = response.nextOffset, nextOffset >= 1, nextOffset < slice.count {
                    queue.insert(Array(slice[nextOffset...]), at: 0)
                } else {
                    // Fail-safe forward-progress guard: avoid infinite loop if server returned invalid offset.
                    break
                }
            }
        }

        return accumulated
    }

    // MARK: - Batch External Join Dispatch + 413 Auto-Halving

    private enum BatchDispatchResult {
        case completed(
            results: [BatchExternalJoinItemResult],
            unknownCandidates: [BatchExternalJoinPreparedCandidate],
            dispatchedCandidates: [BatchExternalJoinPreparedCandidate]
        )
        case rolloutFallback(BatchExternalJoinFallbackReason)
        case cancelled
    }

    private func dispatchExternalJoinBatchWithSplitting(
        candidates: [BatchExternalJoinPreparedCandidate],
        waveIndex: Int,
        batchIndex: Int,
        round: Int,
        startEpoch: UInt64,
        isResubmit: Bool = false,
        metrics: inout BatchMetrics
    ) async -> BatchDispatchResult {
        var dispatchable: [BatchExternalJoinPreparedCandidate] = []
        dispatchable.reserveCapacity(candidates.count)
        for candidate in candidates {
            if candidate.isResync || candidate.descriptor.replaceRetainedGroup {
                switch await storage.acquireResyncSubmissionSlot(candidate: candidate) {
                case .allowed:
                    dispatchable.append(candidate)
                case .cooldownActive(let retryAfterSeconds, _):
                    if !isResubmit {
                        await storage.discardUncommittedCandidate(candidate: candidate)
                    }
                    metrics.outcomes[candidate.descriptor.cid.rawValue] = .cooldownDeferred(
                        retryAfterSeconds: retryAfterSeconds
                    )
                case .degradedNeedsUserRetry(let attemptCount):
                    if !isResubmit {
                        await storage.discardUncommittedCandidate(candidate: candidate)
                    }
                    metrics.outcomes[candidate.descriptor.cid.rawValue] = .degradedNeedsUserRetry(
                        attemptCount: attemptCount
                    )
                }
            } else {
                dispatchable.append(candidate)
            }
        }
        guard !dispatchable.isEmpty else {
            return .completed(results: [], unknownCandidates: [], dispatchedCandidates: [])
        }

        var collectedResults: [BatchExternalJoinItemResult] = []
        var unknownCandidates: [BatchExternalJoinPreparedCandidate] = []
        var queue: [[BatchExternalJoinPreparedCandidate]] = [dispatchable]
        var subBatchSeq = 0

        while !queue.isEmpty {
            let slice = queue.removeFirst()
            guard !slice.isEmpty else { continue }
            guard await isSessionActive(startEpoch: startEpoch) else {
                return .cancelled
            }

            await waitForCircuitBreakerIfOpen(startEpoch: startEpoch)

            subBatchSeq += 1
            let body = BatchExternalJoinRequestBody(items: slice.map(\.wireItem))
            let job = SyncJobRequest(
                syncKind: .e2eeScopeSync,
                trigger: .coldLogin,
                priority: .p3Low,
                scopes: slice.map(\.descriptor.cid.rawValue),
                cursorKey: "b08:join:w\(waveIndex):b\(batchIndex):r\(round):s\(subBatchSeq)",
                batchable: false,
                isForeground: false,
                maxRetriesOverride: 0
            )

            let joinSpan = telemetry?.beginStartupPhase(.externalJoin)
            metrics.batchExternalJoinRequests += 1
            do {
                let outcome = try await scheduler.schedule(job) { [transport] _ in
                    let resp = try await transport.submitBatchExternalJoin(body)
                    return SyncExecutionResult(
                        returnedEvents: resp.results.count,
                        httpStatus: 200,
                        hasMore: false,
                        payload: AnySendableBox(resp)
                    )
                }
                joinSpan?.end()
                if let resp = outcome.payload?.typed(as: BatchExternalJoinResponseBody.self) {
                    collectedResults.append(contentsOf: resp.results)
                } else {
                    unknownCandidates.append(contentsOf: slice)
                }
            } catch {
                joinSpan?.end()
                if let fallbackReason = BatchExternalJoinErrorClassifier.fallbackReason(for: error) {
                    return .rolloutFallback(fallbackReason)
                }
                if BatchExternalJoinErrorClassifier.isSessionCancelled(error) {
                    return .cancelled
                }
                if BatchExternalJoinErrorClassifier.isPayloadTooLarge(error) {
                    // Bellboy guarantees 413 happens BEFORE any DB mutation -> safe to auto-halve!
                    if let split = BatchExternalJoinPackager.splitForPayloadTooLarge(slice) {
                        metrics.split413Count += 1
                        queue.insert(split.right, at: 0)
                        queue.insert(split.left, at: 0)
                        continue
                    } else {
                        // Single item still received 413 -> non-retryable payload too large.
                        // Only discard fresh first-time submissions; unresolved replays must
                        // keep their prepared receipt & pending marker intact.
                        for c in slice {
                            if !isResubmit {
                                await storage.discardUncommittedCandidate(candidate: c)
                            }
                            metrics.outcomes[c.descriptor.cid.rawValue] = .failedNonRetryable(code: "payload_too_large")
                        }
                        continue
                    }
                }
                if let retryAfterMs = BatchExternalJoinErrorClassifier.rateLimitRetryAfterMs(
                    error,
                    nowEpochSeconds: wallClockSeconds()
                ) {
                    // 429 tripped UnifiedSyncScheduler circuit breaker; wait out cooldown then reconcile
                    // via receipts/batch before deciding whether to re-submit (0 duplicate commits).
                    try? await sleepMs(retryAfterMs)
                    unknownCandidates.append(contentsOf: slice)
                    continue
                }
                // Timeout / transport drop / 5xx -> unknown outcome! MUST reconcile via receipts/batch.
                unknownCandidates.append(contentsOf: slice)
            }
        }

        return .completed(
            results: collectedResults,
            unknownCandidates: unknownCandidates,
            dispatchedCandidates: dispatchable
        )
    }

    // MARK: - Unknown-Outcome Recovery via POST /external_join/receipts/batch

    private struct UnknownReconcileOutput {
        var retryableFreshGiCids: [String] = []
        var resubmitNotFoundCandidates: [BatchExternalJoinPreparedCandidate] = []
    }

    private func reconcileUnknownCandidates(
        _ candidates: [BatchExternalJoinPreparedCandidate],
        waveIndex: Int,
        round: Int,
        startEpoch: UInt64,
        metrics: inout BatchMetrics
    ) async -> UnknownReconcileOutput {
        var output = UnknownReconcileOutput()
        let batches = BatchExternalJoinPackager.packReceiptQueryBatches(candidates, config: config)
        let candidateByKey = Dictionary(
            uniqueKeysWithValues: candidates.map { ("\($0.descriptor.cid.rawValue)|\($0.operationId)", $0) }
        )
        let isFinalRound = round >= config.maxRetryRounds

        let trackedCids = candidates.map(\.descriptor.cid)
        let tracking = await storage.beginBulkBackgroundJoinTracking(cids: trackedCids)

        var singleReceiptFallbackCandidates: [BatchExternalJoinPreparedCandidate] = []

        for (batchIndex, receiptBatch) in batches.enumerated() {
            guard await isSessionActive(startEpoch: startEpoch) else {
                for c in receiptBatch where metrics.outcomes[c.descriptor.cid.rawValue] == nil {
                    metrics.outcomes[c.descriptor.cid.rawValue] = .cancelled
                }
                await storage.endBulkBackgroundJoinTracking(cids: trackedCids)
                return output
            }

            do {
                let items = try await fetchReceiptsBatchPaginated(
                    candidates: receiptBatch,
                    waveIndex: waveIndex,
                    batchIndex: batchIndex,
                    round: round,
                    startEpoch: startEpoch,
                    metrics: &metrics
                )

                var seenKeys = Set<String>()
                for item in items {
                    let key = "\(item.cid)|\(item.operationId.lowercased())"
                    guard let candidate = candidateByKey[key] else { continue }
                    seenKeys.insert(key)

                    switch item.status {
                    case "accepted":
                        if item.deliveryPending != true,
                           let validated = BatchExternalJoinReceiptValidator.validateAccepted(
                            receipt: item.externalJoinReceipt,
                            acceptanceCursor: item.acceptanceCursor,
                            candidate: candidate
                        ) {
                            do {
                                try await storage.commitAcceptedCandidate(
                                    candidate: candidate,
                                    validation: validated,
                                    acceptanceCursor: item.acceptanceCursor,
                                    isForeground: false,
                                    wsConnectedAtStart: tracking.wsConnectedAtStart,
                                    wsDisconnectGenAtStart: tracking.wsDisconnectGenAtStart
                                )
                                if candidate.isResync || candidate.descriptor.replaceRetainedGroup {
                                    await storage.recordResyncLostResponseRecovered(candidate: candidate)
                                }
                                metrics.outcomes[candidate.descriptor.cid.rawValue] = .accepted
                            } catch {
                                metrics.outcomes[candidate.descriptor.cid.rawValue] = .failedTransportOrStorage(code: "commit_failed")
                            }
                        } else {
                            singleReceiptFallbackCandidates.append(candidate)
                        }

                    case "rejected":
                        if BatchExternalJoinReceiptValidator.validateRejected(
                            receipt: item.rejectedReceipt,
                            candidate: candidate
                        ) {
                            do {
                                try await storage.retireRejectedCandidate(candidate: candidate)
                                if candidate.isResync || candidate.descriptor.replaceRetainedGroup {
                                    let recorded = await storage.recordResyncAttemptRejected(
                                        candidate: candidate,
                                        reason: item.rejectionReason ?? "rejected"
                                    )
                                    if recorded.isDegradedNeedsUserRetry {
                                        metrics.outcomes[candidate.descriptor.cid.rawValue] = .degradedNeedsUserRetry(
                                            attemptCount: recorded.attemptCount
                                        )
                                        continue
                                    }
                                }
                                if item.retryable != false && !isFinalRound {
                                    output.retryableFreshGiCids.append(candidate.descriptor.cid.rawValue)
                                } else if item.retryable == false {
                                    metrics.outcomes[candidate.descriptor.cid.rawValue] = .failedNonRetryable(
                                        code: item.rejectionReason ?? "rejected"
                                    )
                                } else {
                                    metrics.outcomes[candidate.descriptor.cid.rawValue] = .failedRetryExhausted(
                                        code: item.rejectionReason ?? "rejected"
                                    )
                                }
                            } catch {
                                metrics.outcomes[candidate.descriptor.cid.rawValue] = .failedTransportOrStorage(code: "retire_failed")
                            }
                        } else {
                            // Tampered rejected_receipt -> DO NOT retire candidate; fail closed!
                            metrics.outcomes[candidate.descriptor.cid.rawValue] = .failedTamperedReceipt
                        }

                    case "not_found":
                        // Server has no record of this operation_id -> safe to re-submit!
                        output.resubmitNotFoundCandidates.append(candidate)

                    case "error":
                        if item.errorCode == "single_receipt_reconciliation_required" {
                            singleReceiptFallbackCandidates.append(candidate)
                        } else if item.retryable == false {
                            metrics.outcomes[candidate.descriptor.cid.rawValue] = .failedNonRetryable(
                                code: item.errorCode ?? "receipt_error"
                            )
                        } else {
                            singleReceiptFallbackCandidates.append(candidate)
                        }

                    default:
                        singleReceiptFallbackCandidates.append(candidate)
                    }
                }

                // Any omitted item falls back to single GET /receipt.
                for c in receiptBatch {
                    let key = "\(c.descriptor.cid.rawValue)|\(c.operationId)"
                    if !seenKeys.contains(key) && metrics.outcomes[c.descriptor.cid.rawValue] == nil {
                        singleReceiptFallbackCandidates.append(c)
                    }
                }
            } catch {
                if BatchExternalJoinErrorClassifier.isSessionCancelled(error) {
                    for c in receiptBatch where metrics.outcomes[c.descriptor.cid.rawValue] == nil {
                        metrics.outcomes[c.descriptor.cid.rawValue] = .cancelled
                    }
                    await storage.endBulkBackgroundJoinTracking(cids: trackedCids)
                    return output
                }
                // Fallback to single GET /receipt for items in this batch (e.g. 503/404/405 or transport error).
                singleReceiptFallbackCandidates.append(contentsOf: receiptBatch)
            }
        }

        // Single GET /v1/e2ee/channels/{type}/{id}/external_join/operations/{operation_id} fallback.
        for candidate in singleReceiptFallbackCandidates {
            let cidRaw = candidate.descriptor.cid.rawValue
            guard metrics.outcomes[cidRaw] == nil else { continue }
            guard await isSessionActive(startEpoch: startEpoch) else {
                metrics.outcomes[cidRaw] = .cancelled
                continue
            }
            metrics.singleReceiptFallbackCount += 1
            let receiptSpan = telemetry?.beginStartupPhase(.receipt)
            do {
                let singleOutcome = try await transport.reconcileSingleExternalJoinReceipt(candidate: candidate)
                receiptSpan?.end()
                switch singleOutcome {
                case .accepted(let validated, let cursor):
                    try await storage.commitAcceptedCandidate(
                        candidate: candidate,
                        validation: validated,
                        acceptanceCursor: cursor,
                        isForeground: false,
                        wsConnectedAtStart: tracking.wsConnectedAtStart,
                        wsDisconnectGenAtStart: tracking.wsDisconnectGenAtStart
                    )
                    if candidate.isResync || candidate.descriptor.replaceRetainedGroup {
                        await storage.recordResyncLostResponseRecovered(candidate: candidate)
                    }
                    metrics.outcomes[cidRaw] = .accepted
                case .rejectedHeadConflict:
                    try await storage.retireRejectedCandidate(candidate: candidate)
                    if candidate.isResync || candidate.descriptor.replaceRetainedGroup {
                        let recorded = await storage.recordResyncAttemptRejected(
                            candidate: candidate,
                            reason: "head_conflict"
                        )
                        if recorded.isDegradedNeedsUserRetry {
                            metrics.outcomes[cidRaw] = .degradedNeedsUserRetry(attemptCount: recorded.attemptCount)
                            continue
                        }
                    }
                    if !isFinalRound {
                        output.retryableFreshGiCids.append(cidRaw)
                    } else {
                        metrics.outcomes[cidRaw] = .failedRetryExhausted(code: "head_conflict")
                    }
                case .outcomeUnknown:
                    output.resubmitNotFoundCandidates.append(candidate)
                case .failed(let code):
                    metrics.outcomes[cidRaw] = .failedTransportOrStorage(code: code)
                }
            } catch {
                receiptSpan?.end()
                metrics.outcomes[cidRaw] = .failedTransportOrStorage(code: "single_receipt_failed")
            }
        }

        await storage.endBulkBackgroundJoinTracking(cids: trackedCids)
        return output
    }

    private func fetchReceiptsBatchPaginated(
        candidates: [BatchExternalJoinPreparedCandidate],
        waveIndex: Int,
        batchIndex: Int,
        round: Int,
        startEpoch: UInt64,
        metrics: inout BatchMetrics
    ) async throws -> [BatchExternalJoinReceiptItemResult] {
        var accumulated: [BatchExternalJoinReceiptItemResult] = []
        var queue: [[BatchExternalJoinPreparedCandidate]] = [candidates]
        var pageSeq = 0

        while !queue.isEmpty {
            let slice = queue.removeFirst()
            guard !slice.isEmpty else { continue }
            guard await isSessionActive(startEpoch: startEpoch) else {
                throw UnifiedSyncSchedulerError.sessionCancelled(reason: "session_epoch_changed", epoch: startEpoch)
            }

            pageSeq += 1
            let body = BatchExternalJoinReceiptsRequestBody(items: slice.map(\.receiptQueryItem))
            let job = SyncJobRequest(
                syncKind: .e2eeScopeSync,
                trigger: .coldLogin,
                priority: .p3Low,
                scopes: slice.map(\.descriptor.cid.rawValue),
                cursorKey: "b08:rcpt:w\(waveIndex):b\(batchIndex):r\(round):p\(pageSeq)",
                batchable: false,
                isForeground: false,
                maxRetriesOverride: 0
            )

            let receiptSpan = telemetry?.beginStartupPhase(.receipt)
            metrics.batchReceiptRequests += 1
            let response: BatchExternalJoinReceiptsResponseBody
            do {
                let outcome = try await scheduler.schedule(job) { [transport] _ in
                    let resp = try await transport.fetchExternalJoinReceiptsBatch(body)
                    return SyncExecutionResult(
                        returnedEvents: resp.results.count,
                        httpStatus: 200,
                        hasMore: false,
                        payload: AnySendableBox(resp)
                    )
                }
                receiptSpan?.end()
                guard let decoded = outcome.payload?.typed(as: BatchExternalJoinReceiptsResponseBody.self) else {
                    throw ClientError.Unexpected("missing_batch_receipts_payload")
                }
                response = decoded
            } catch {
                receiptSpan?.end()
                if BatchExternalJoinErrorClassifier.isPayloadTooLarge(error),
                   let split = BatchExternalJoinPackager.splitForPayloadTooLarge(slice) {
                    metrics.split413Count += 1
                    queue.insert(split.right, at: 0)
                    queue.insert(split.left, at: 0)
                    continue
                }
                throw error
            }

            accumulated.append(contentsOf: response.results)

            if response.truncatedByByteBudget {
                if let nextOffset = response.nextOffset, nextOffset >= 1, nextOffset < slice.count {
                    queue.insert(Array(slice[nextOffset...]), at: 0)
                } else {
                    break
                }
            }
        }

        return accumulated
    }

    private func resubmitNotFoundCandidates(
        _ candidates: [BatchExternalJoinPreparedCandidate],
        waveIndex: Int,
        round: Int,
        startEpoch: UInt64,
        metrics: inout BatchMetrics
    ) async -> [String] {
        var retryFreshGiCids: [String] = []
        let isFinalRound = round >= config.maxRetryRounds
        let batches = BatchExternalJoinPackager.packExternalJoinBatches(candidates, config: config)
        let candidateByCid = Dictionary(uniqueKeysWithValues: candidates.map { ($0.descriptor.cid.rawValue, $0) })

        for (idx, batch) in batches.enumerated() {
            let tracking = await storage.beginBulkBackgroundJoinTracking(cids: batch.map(\.descriptor.cid))
            let result = await dispatchExternalJoinBatchWithSplitting(
                candidates: batch,
                waveIndex: waveIndex,
                batchIndex: 10_000 + idx,
                round: round,
                startEpoch: startEpoch,
                isResubmit: true,
                metrics: &metrics
            )
            await storage.endBulkBackgroundJoinTracking(cids: batch.map(\.descriptor.cid))

            switch result {
            case .completed(let items, let stillUnknown, _):
                for item in items {
                    guard let candidate = candidateByCid[item.cid] else { continue }
                    if item.status == "accepted",
                       let validated = BatchExternalJoinReceiptValidator.validateAccepted(
                           receipt: item.externalJoinReceipt,
                           acceptanceCursor: item.acceptanceCursor,
                           candidate: candidate
                       ) {
                        do {
                            try await storage.commitAcceptedCandidate(
                                candidate: candidate,
                                validation: validated,
                                acceptanceCursor: item.acceptanceCursor,
                                isForeground: false,
                                wsConnectedAtStart: tracking.wsConnectedAtStart,
                                wsDisconnectGenAtStart: tracking.wsDisconnectGenAtStart
                            )
                            if candidate.isResync || candidate.descriptor.replaceRetainedGroup {
                                await storage.recordResyncAccepted(candidate: candidate)
                            }
                            metrics.outcomes[item.cid] = .accepted
                        } catch {
                            metrics.outcomes[item.cid] = .failedTransportOrStorage(code: "commit_failed")
                        }
                    } else if item.errorCode == MlsExternalCommitResyncCoordinator.resyncCooldownExceededReason {
                        // B09-PARITY-15: This is a replay of an already-submitted `operation_id`
                        // after an ambiguous first POST + `not_found`/`outcome_unknown` receipt.
                        // An earlier overlapping submission can still commit on Bellboy, so we MUST
                        // preserve both the prepared local receipt and pending generation marker
                        // (NEVER call `discardUncommittedCandidate`) while recording server
                        // cooldown and settling unaffected batch siblings cleanly.
                        let retryAfter = MlsExternalCommitResyncCoordinator.clampedCooldownSeconds(
                            item.retryAfterSeconds
                        )
                        let recorded = await storage.recordResyncCooldownExceeded(
                            candidate: candidate,
                            retryAfterSeconds: retryAfter
                        )
                        if recorded.isDegradedNeedsUserRetry {
                            metrics.outcomes[item.cid] = .degradedNeedsUserRetry(attemptCount: recorded.attemptCount)
                        } else {
                            metrics.outcomes[item.cid] = .cooldownDeferred(retryAfterSeconds: retryAfter)
                        }
                    } else if let rejected = item.rejectedReceipt {
                        if BatchExternalJoinReceiptValidator.validateRejected(receipt: rejected, candidate: candidate) {
                            do {
                                try await storage.retireRejectedCandidate(candidate: candidate)
                                if candidate.isResync || candidate.descriptor.replaceRetainedGroup {
                                    let recorded = await storage.recordResyncAttemptRejected(
                                        candidate: candidate,
                                        reason: item.errorCode ?? "rejected"
                                    )
                                    if recorded.isDegradedNeedsUserRetry {
                                        metrics.outcomes[item.cid] = .degradedNeedsUserRetry(attemptCount: recorded.attemptCount)
                                        continue
                                    }
                                }
                                if item.retryable == true && !isFinalRound {
                                    retryFreshGiCids.append(item.cid)
                                } else if item.retryable == false {
                                    metrics.outcomes[item.cid] = .failedNonRetryable(code: item.errorCode ?? "rejected")
                                } else {
                                    metrics.outcomes[item.cid] = .failedRetryExhausted(code: item.errorCode ?? "rejected")
                                }
                            } catch {
                                metrics.outcomes[item.cid] = .failedTransportOrStorage(code: "retire_failed")
                            }
                        } else {
                            metrics.outcomes[item.cid] = .failedTamperedReceipt
                        }
                    } else if item.retryable == false {
                        // Preserve unresolved replay candidate unless Bellboy provided a validated
                        // canonical `rejectedReceipt` (handled above).
                        metrics.outcomes[item.cid] = .failedNonRetryable(code: item.errorCode ?? "resubmit_error")
                    } else {
                        metrics.outcomes[item.cid] = .failedRetryExhausted(code: item.errorCode ?? "resubmit_error")
                    }
                }
                for unknown in stillUnknown where metrics.outcomes[unknown.descriptor.cid.rawValue] == nil {
                    if unknown.isResync || unknown.descriptor.replaceRetainedGroup {
                        let recorded = await storage.finalizeFailedResyncSubmission(candidate: unknown)
                        if recorded.isDegradedNeedsUserRetry {
                            metrics.outcomes[unknown.descriptor.cid.rawValue] = .degradedNeedsUserRetry(
                                attemptCount: recorded.attemptCount
                            )
                            continue
                        }
                    }
                    metrics.outcomes[unknown.descriptor.cid.rawValue] = .failedRetryExhausted(code: "unknown_after_resubmit")
                }
            case .rolloutFallback(let reason):
                metrics.fallbackReason = reason
                await runSingleChannelFallback(
                    batch.map(\.descriptor),
                    explicitForegroundCids: [],
                    startEpoch: startEpoch,
                    metrics: &metrics
                )
            case .cancelled:
                for c in batch where metrics.outcomes[c.descriptor.cid.rawValue] == nil {
                    metrics.outcomes[c.descriptor.cid.rawValue] = .cancelled
                }
            }
        }
        return retryFreshGiCids
    }

    // MARK: - Clean Single-Channel Fallback (`B06` + `B07`)

    private func runSingleChannelFallback(
        _ descriptors: [BatchExternalJoinChannelDescriptor],
        explicitForegroundCids: Set<String>,
        startEpoch: UInt64,
        metrics: inout BatchMetrics
    ) async {
        let ordered = BatchExternalJoinPackager.orderParentBeforeGatedTopics(descriptors)
        for descriptor in ordered {
            let cidRaw = descriptor.cid.rawValue
            guard metrics.outcomes[cidRaw] == nil else { continue }
            guard await isSessionActive(startEpoch: startEpoch) else {
                metrics.outcomes[cidRaw] = .cancelled
                continue
            }
            if !descriptor.replaceRetainedGroup, await storage.isGroupAlreadyLoaded(cid: descriptor.cid) {
                metrics.outcomes[cidRaw] = .alreadyLoaded
                continue
            }
            let isFg = descriptor.isForeground || explicitForegroundCids.contains(cidRaw)
            metrics.singleExternalJoinFallbackCount += 1
            do {
                let job = SyncJobRequest(
                    syncKind: .e2eeScopeSync,
                    trigger: isFg ? .sendBlocked : .coldLogin,
                    priority: isFg ? .p0Critical : .p3Low,
                    scopes: [cidRaw],
                    cursorKey: "b08:single_fallback:\(cidRaw)",
                    batchable: false,
                    isForeground: isFg,
                    maxRetriesOverride: 0
                )
                _ = try await scheduler.schedule(job) { [transport] _ in
                    try await transport.fallbackSingleExternalJoin(
                        descriptor: descriptor,
                        isForeground: isFg
                    )
                    return SyncExecutionResult(returnedEvents: 0, httpStatus: 200)
                }
                metrics.outcomes[cidRaw] = .fellBackToSingle
            } catch {
                if BatchExternalJoinErrorClassifier.isSessionCancelled(error) {
                    metrics.outcomes[cidRaw] = .cancelled
                } else if let budgetError = error as? ExternalJoinResyncBudgetExhaustedError {
                    metrics.outcomes[cidRaw] = .degradedNeedsUserRetry(attemptCount: budgetError.attemptCount)
                } else if let cooldownError = error as? ExternalJoinResyncCooldownError {
                    if cooldownError.isDegradedNeedsUserRetry {
                        metrics.outcomes[cidRaw] = .degradedNeedsUserRetry(attemptCount: cooldownError.attemptCount)
                    } else {
                        metrics.outcomes[cidRaw] = .cooldownDeferred(retryAfterSeconds: cooldownError.retryAfterSeconds)
                    }
                } else {
                    metrics.outcomes[cidRaw] = .failedTransportOrStorage(code: "single_fallback_failed")
                }
            }
        }
    }

    // MARK: - Helpers

    private struct BatchSettlementDelta: Sendable {
        var outcomes: [String: BatchExternalJoinChannelOutcome] = [:]
        var retryableCids: [String] = []
        var needsUnknownReconciliation: [BatchExternalJoinPreparedCandidate] = []
    }

    private func isSessionActive(startEpoch: UInt64) async -> Bool {
        guard !Task.isCancelled else { return false }
        let currentEpoch = await scheduler.currentSessionEpoch
        return currentEpoch == startEpoch
    }

    private func waitForCircuitBreakerIfOpen(startEpoch: UInt64) async {
        let snap = await scheduler.snapshot()
        guard snap.sessionEpoch == startEpoch else { return }
        if await scheduler.isCircuitBreakerOpen() {
            let nowMs = clockMs()
            let waitMs = max(0, snap.circuitOpenUntilMs - nowMs)
            if waitMs > 0 {
                try? await sleepMs(min(waitMs, 30_000))
            }
        }
    }

    private func makeReport(
        usedBatchMode: Bool,
        foreground: [BatchExternalJoinChannelDescriptor],
        background: [BatchExternalJoinChannelDescriptor],
        metrics: BatchMetrics
    ) -> BatchExternalJoinRunReport {
        BatchExternalJoinRunReport(
            usedBatchMode: usedBatchMode,
            fallbackReason: metrics.fallbackReason,
            foregroundCids: foreground.map(\.cid.rawValue),
            backgroundCids: background.map(\.cid.rawValue),
            outcomesByCid: metrics.outcomes,
            batchGroupInfoRequests: metrics.batchGroupInfoRequests,
            batchExternalJoinRequests: metrics.batchExternalJoinRequests,
            batchReceiptRequests: metrics.batchReceiptRequests,
            singleReceiptFallbackCount: metrics.singleReceiptFallbackCount,
            singleExternalJoinFallbackCount: metrics.singleExternalJoinFallbackCount,
            split413Count: metrics.split413Count,
            retryRoundsExecuted: metrics.retryRoundsExecuted,
            streamingPersistBatchCount: metrics.streamingPersistBatchCount
        )
    }
}
