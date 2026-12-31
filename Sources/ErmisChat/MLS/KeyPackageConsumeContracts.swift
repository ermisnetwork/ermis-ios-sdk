//
// Copyright 2025 Ermis Inc.
//

import CryptoKit
import Foundation
import Security
import open_mls_ios

/// Frozen B02 semantic consumption purposes for Bellboy KeyPackage consumption endpoints.
public enum KeyPackageConsumePurpose: String, Codable, Equatable {
    case createDm = "create_dm"
    case createTeam = "create_team"
    case addMembers = "add_members"
    case enableE2ee = "enable_e2ee"
    case createGatedTopic = "create_gated_topic"
    case ownDevices = "own_devices"
}

/// RFC 9562 UUIDv7 generator and exact structured-reason classifiers for B02 KeyPackage security.
public enum KeyPackageIdempotency {
    /// Generates a lowercase canonical RFC 9562 UUIDv7 string encoding `unixMs` in the top 48 bits,
    /// version nibble `7` (`0111`), and RFC 9562 variant `10xx`.
    public static func generateUuidV7(unixMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)) -> String {
        let clampedMs = UInt64(max(0, unixMs))
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        bytes[0] = UInt8((clampedMs >> 40) & 0xff)
        bytes[1] = UInt8((clampedMs >> 32) & 0xff)
        bytes[2] = UInt8((clampedMs >> 24) & 0xff)
        bytes[3] = UInt8((clampedMs >> 16) & 0xff)
        bytes[4] = UInt8((clampedMs >> 8) & 0xff)
        bytes[5] = UInt8(clampedMs & 0xff)
        // Version 7 (0111xxxx)
        bytes[6] = (bytes[6] & 0x0f) | 0x70
        // RFC 9562 variant (10xxxxxx)
        bytes[8] = (bytes[8] & 0x3f) | 0x80

        let uuidTuple: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: uuidTuple).uuidString.lowercased()
    }

    /// Normalizes a valid UUID string to canonical lowercase hyphenated format, or returns `nil`.
    public static func validUuidOrNil(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return UUID(uuidString: trimmed)?.uuidString.lowercased()
    }

    /// Extracts `(httpStatusCode, structuredReason)` strictly from `ErmisApiError` (directly or
    /// wrapped in `ClientError.underlyingError`) — NEVER substring-matching freeform diagnostic text.
    public static func extractStructuredApiError(_ error: Error) -> (statusCode: Int, reason: String?)? {
        let apiError: ErmisApiError?
        if let direct = error as? ErmisApiError {
            apiError = direct
        } else if let clientError = error as? ClientError {
            apiError = clientError.underlyingError as? ErmisApiError
        } else {
            apiError = nil
        }
        guard let apiError else { return nil }
        let normalizedReason = apiError.reason?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return (
            statusCode: apiError.httpStatusCode,
            reason: (normalizedReason?.isEmpty == false) ? normalizedReason : nil
        )
    }

    public static func isMlsDeviceUnauthorized(_ error: Error) -> Bool {
        guard let parsed = extractStructuredApiError(error) else { return false }
        return parsed.statusCode == 403 && parsed.reason == "mls_device_unauthorized"
    }

    public static func isReplayUnavailable409(_ error: Error) -> Bool {
        guard let parsed = extractStructuredApiError(error) else { return false }
        return parsed.statusCode == 409 && parsed.reason == "key_package_idempotency_replay_unavailable"
    }

    public static func isAlreadyEnabledError(_ error: Error) -> Bool {
        let apiError: ErmisApiError?
        if let direct = error as? ErmisApiError {
            apiError = direct
        } else if let clientError = error as? ClientError {
            apiError = clientError.underlyingError as? ErmisApiError
        } else {
            apiError = nil
        }
        guard let apiError, apiError.httpStatusCode == 400 || apiError.httpStatusCode == 409 else {
            return false
        }
        if apiError.reason?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "already_enabled" {
            return true
        }
        let lower = apiError.message.lowercased()
        return lower.contains("already enabled") ||
            lower.contains("already_enabled") ||
            lower.contains("concurrent enable")
    }

    public static func isDefinitePreCommitRejection(_ error: Error) -> Bool {
        if isAlreadyEnabledError(error) { return false }
        guard let parsed = extractStructuredApiError(error) else { return false }
        switch parsed.statusCode {
        case 400, 401, 403, 404, 410, 422:
            return true
        case 409:
            return parsed.reason == "key_package_idempotency_conflict"
        default:
            return false
        }
    }

    /// Resolves `welcome_target_user_ids` for `POST /v1/e2ee/channels/{type}/{id}/enable`.
    /// For a nonempty Welcome, ALWAYS returns the exact sorted non-blank `coveredUserIds` (including
    /// the caller when only creator sibling devices had KeyPackages), so Bellboy NEVER interprets an
    /// omitted field as "all active peers". Reserves `nil` strictly for the no-Welcome case.
    public static func resolveEnableWelcomeTargetUserIds(
        coveredUserIds: Set<String>,
        hasNonEmptyWelcome: Bool
    ) -> [String]? {
        guard hasNonEmptyWelcome else { return nil }
        return Array(
            Set(coveredUserIds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        ).sorted()
    }

    /// Member eligibility snapshot used when filtering gated-topic MLS bootstrap rosters (`#11-P0`).
    ///
    /// Matches Bellboy's `is_member_eligible_for_mls_bootstrap(&ChannelType::Topic, member)`:
    /// - Eligible: active joined roles (`owner`, `admin`, `moder`, `member`) with `!isBanned && !isBlocked`.
    ///   Group Admin Muted (`restricted_until`) active members remain eligible (decision `M2`).
    /// - Excluded: `pending`, `rejected`, `skipped`, unknown/missing roles, `isBanned`, and `isBlocked`.
    public struct MemberBootstrapEligibilityInput: Equatable {
        public let userId: String
        public let role: MemberRole?
        public let isBanned: Bool
        public let isBlocked: Bool

        public init(
            userId: String,
            role: MemberRole?,
            isBanned: Bool = false,
            isBlocked: Bool = false
        ) {
            self.userId = userId
            self.role = role
            self.isBanned = isBanned
            self.isBlocked = isBlocked
        }

        public var isEligibleForGatedTopicBootstrap: Bool {
            guard !isBanned, !isBlocked, let role else { return false }
            return role.isJoined
        }
    }

    /// Filters gated-topic bootstrap targets against known parent channel members (`#11-P0`),
    /// excluding `Pending`, `Rejected`, `Skipped`, `Banned`, and `Blocked` members (and non-members
    /// when `parentRosterComplete` is `true`) from KeyPackage fetches and `welcome_target_user_ids`.
    public static func filterGatedTopicBootstrapTargets(
        requestedUserIds: [String],
        currentUserId: String?,
        parentMembers: [MemberBootstrapEligibilityInput],
        parentRosterComplete: Bool
    ) -> (eligibleTargets: [String], excludedUserIds: Set<String>) {
        let normalizedRequested = Array(
            Set(
                requestedUserIds
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        ).sorted()

        guard !parentMembers.isEmpty else {
            return (eligibleTargets: normalizedRequested, excludedUserIds: [])
        }

        var eligibleParentIds = Set<String>()
        var ineligibleParentIds = Set<String>()
        for member in parentMembers {
            let trimmedId = member.userId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedId.isEmpty else { continue }
            if member.isEligibleForGatedTopicBootstrap {
                eligibleParentIds.insert(trimmedId)
            } else {
                ineligibleParentIds.insert(trimmedId)
            }
        }
        // If a user somehow appears in both, treat as ineligible (fail-closed).
        eligibleParentIds.subtract(ineligibleParentIds)

        var candidates: Set<String>
        if normalizedRequested.isEmpty {
            candidates = eligibleParentIds
            if let current = currentUserId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !current.isEmpty,
               !ineligibleParentIds.contains(current) {
                candidates.insert(current)
            }
        } else {
            candidates = Set(normalizedRequested).subtracting(ineligibleParentIds)
            if parentRosterComplete {
                candidates = candidates.intersection(eligibleParentIds)
            }
        }

        return (eligibleTargets: Array(candidates).sorted(), excludedUserIds: ineligibleParentIds)
    }
}

/// Thread-safe logical-operation idempotency key coordinator for KeyPackage consumption retries.
public final class KeyPackageConsumeIdempotencyCoordinator {
    public static let reuseTtlMs: Int64 = 60_000
    public static let maxEntries: Int = 256

    public enum AcquireResult: Equatable {
        case key(String)
        case replayUnavailable(String)
        case capacityExceeded
    }

    private struct Entry {
        let key: String
        let cid: String?
        var expiresAtMs: Int64
        var lastObservedMs: Int64
        var replayUnavailable: Bool
        var hadUncertainOrCommittedAttempt: Bool
        var inFlightCount: Int
        var pendingRetireWhenIdle: Bool
    }

    private let lock = NSLock()
    private let nowMs: () -> Int64
    private var entries: [String: Entry] = [:]

    public init(nowMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000.0) }) {
        self.nowMs = nowMs
    }

    public func buildScopeKey(
        userId: String?,
        deviceId: String?,
        projectId: String?,
        endpoint: String,
        purpose: KeyPackageConsumePurpose,
        cid: String? = nil,
        parentCid: String? = nil,
        countPerDevice: Int = 1,
        targets: [String] = []
    ) -> String {
        let canonicalTargets = Array(Set(targets)).sorted().joined(separator: ",")
        return [
            userId ?? "",
            deviceId ?? "",
            projectId ?? "",
            endpoint,
            purpose.rawValue,
            cid ?? "",
            parentCid ?? "",
            String(countPerDevice),
            canonicalTargets,
        ].joined(separator: "|")
    }

    public func acquireKey(scopeKey: String, cid: String? = nil) -> AcquireResult {
        lock.lock()
        defer { lock.unlock() }
        let now = nowMs()
        pruneExpiredLocked(now: now)
        if var existing = entries[scopeKey] {
            if existing.replayUnavailable {
                existing.lastObservedMs = max(existing.lastObservedMs, now)
                entries[scopeKey] = existing
                return .replayUnavailable(existing.key)
            }
            existing.lastObservedMs = max(existing.lastObservedMs, now)
            existing.inFlightCount += 1
            existing.pendingRetireWhenIdle = false
            entries[scopeKey] = existing
            return .key(existing.key)
        }
        if entries.count >= Self.maxEntries {
            return .capacityExceeded
        }
        let fresh = KeyPackageIdempotency.generateUuidV7(unixMs: now)
        let normalizedCid = cid?.trimmingCharacters(in: .whitespacesAndNewlines)
        entries[scopeKey] = Entry(
            key: fresh,
            cid: (normalizedCid?.isEmpty == false) ? normalizedCid : nil,
            expiresAtMs: Self.safeAdd(now, Self.reuseTtlMs),
            lastObservedMs: now,
            replayUnavailable: false,
            hadUncertainOrCommittedAttempt: false,
            inFlightCount: 1,
            pendingRetireWhenIdle: false
        )
        return .key(fresh)
    }

    public func markCommitted(scopeKey: String, expectedKey: String) {
        lock.lock()
        defer { lock.unlock() }
        let now = nowMs()
        guard var existing = entries[scopeKey], existing.key == expectedKey else { return }
        existing.inFlightCount = max(0, existing.inFlightCount - 1)
        existing.hadUncertainOrCommittedAttempt = true
        existing.pendingRetireWhenIdle = false
        existing.lastObservedMs = max(existing.lastObservedMs, now)
        existing.expiresAtMs = max(existing.expiresAtMs, Self.safeAdd(now, Self.reuseTtlMs))
        entries[scopeKey] = existing
    }

    public func fenceReplayUnavailable(scopeKey: String, expectedKey: String) {
        lock.lock()
        defer { lock.unlock() }
        let now = nowMs()
        guard var existing = entries[scopeKey], existing.key == expectedKey else { return }
        existing.inFlightCount = max(0, existing.inFlightCount - 1)
        existing.replayUnavailable = true
        existing.hadUncertainOrCommittedAttempt = true
        existing.pendingRetireWhenIdle = false
        existing.lastObservedMs = max(existing.lastObservedMs, now)
        existing.expiresAtMs = max(existing.expiresAtMs, Self.safeAdd(now, Self.reuseTtlMs))
        entries[scopeKey] = existing
    }

    public func retireKey(scopeKey: String, expectedKey: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if var existing = entries[scopeKey], expectedKey == nil || existing.key == expectedKey {
            if existing.inFlightCount == 0 {
                entries.removeValue(forKey: scopeKey)
            } else {
                existing.pendingRetireWhenIdle = true
                entries[scopeKey] = existing
            }
        }
        pruneExpiredLocked(now: nowMs())
    }

    public func recordError(
        scopeKey: String,
        expectedKey: String,
        error: Error,
        consumedOnServer: Bool = false
    ) {
        lock.lock()
        defer { lock.unlock() }
        let now = nowMs()
        guard var existing = entries[scopeKey], existing.key == expectedKey else {
            pruneExpiredLocked(now: now)
            return
        }
        existing.inFlightCount = max(0, existing.inFlightCount - 1)
        if consumedOnServer {
            existing.hadUncertainOrCommittedAttempt = true
            existing.pendingRetireWhenIdle = false
            existing.lastObservedMs = max(existing.lastObservedMs, now)
            existing.expiresAtMs = max(existing.expiresAtMs, Self.safeAdd(now, Self.reuseTtlMs))
            entries[scopeKey] = existing
            return
        }
        if KeyPackageIdempotency.isReplayUnavailable409(error) {
            existing.replayUnavailable = true
            existing.hadUncertainOrCommittedAttempt = true
            existing.pendingRetireWhenIdle = false
            existing.lastObservedMs = max(existing.lastObservedMs, now)
            existing.expiresAtMs = max(existing.expiresAtMs, Self.safeAdd(now, Self.reuseTtlMs))
            entries[scopeKey] = existing
            return
        }
        let isDefinite = KeyPackageIdempotency.isDefinitePreCommitRejection(error)
        if existing.hadUncertainOrCommittedAttempt {
            existing.lastObservedMs = max(existing.lastObservedMs, now)
            if !isDefinite {
                // B02-AND-05: An overlapping ambiguous outcome MUST cancel any deferred retirement
                // so the original UUIDv7 remains protected through latest-failure + 60s TTL.
                existing.pendingRetireWhenIdle = false
                existing.expiresAtMs = max(existing.expiresAtMs, Self.safeAdd(now, Self.reuseTtlMs))
            }
            entries[scopeKey] = existing
            return
        }
        if isDefinite {
            if existing.inFlightCount == 0 {
                entries.removeValue(forKey: scopeKey)
                pruneExpiredLocked(now: now)
            } else {
                existing.lastObservedMs = max(existing.lastObservedMs, now)
                existing.pendingRetireWhenIdle = true
                entries[scopeKey] = existing
            }
            return
        }
        // Ambiguous failure (network timeout / lost reply / 5xx): mark uncertain and anchor TTL.
        existing.hadUncertainOrCommittedAttempt = true
        existing.pendingRetireWhenIdle = false
        existing.lastObservedMs = max(existing.lastObservedMs, now)
        existing.expiresAtMs = max(existing.expiresAtMs, Self.safeAdd(now, Self.reuseTtlMs))
        entries[scopeKey] = existing
    }

    public func abandon(cidOrScope: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard let target = cidOrScope else {
            entries = entries.filter { $0.value.inFlightCount > 0 }
            return
        }
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        entries = entries.filter { key, entry in
            if entry.inFlightCount > 0 { return true }
            return key != trimmed && entry.cid != trimmed
        }
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
    }

    var activeSize: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    private func pruneExpiredLocked(now: Int64) {
        entries = entries.filter { _, entry in
            if entry.inFlightCount > 0 { return true }
            if entry.pendingRetireWhenIdle { return false }
            return !(now >= entry.lastObservedMs && now >= entry.expiresAtMs)
        }
    }

    private static func safeAdd(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? Int64.max : sum
    }
}

/// Repository-scoped single-flight MLS bootstrap ownership and staged-request coordinator.
/// Survives transient `ChannelUpdater` instances and protects potentially accepted MLS groups from
/// concurrent overwrites or destructive retry deletions.
public final class MlsBootstrapOperationCoordinator {
    public struct ScopeKey: Hashable {
        public let userId: String
        public let deviceId: String
        public let projectId: String
        public let targetKey: String

        public init(userId: String, deviceId: String, projectId: String, targetKey: String) {
            self.userId = userId
            self.deviceId = deviceId
            self.projectId = projectId
            self.targetKey = targetKey
        }
    }

    public struct OperationToken: Equatable {
        public let scope: ScopeKey
        public let id: String
    }

    public struct PersistedCreateChannelPayload: Codable, Equatable {
        public let cidRaw: String
        public let channelTypeRaw: String
        public let projectId: String
        public let parentCidRaw: String?
        public let topicCidRaw: String?
        public let name: String?
        public let description: String?
        public let imageURL: String?
        public let isPublic: Bool?
        public let saveMessage: Bool?
        public let members: [String]
        public let invites: [String]
        public let coolDownDuration: Int?
        public let filterWords: [String]?
        public let gate: Bool?
        public let mlsEnabled: Bool?
        public let e2eeInviteJoinMode: E2eeInviteJoinMode?
        public let commit: [UInt8]?
        public let welcome: [UInt8]?
        public let epoch: Int?
        public let ratchetTree: [UInt8]?
        public let groupInfo: [UInt8]?
        public let welcomeTargetUserIds: [String]?

        init(query: ChannelQuery, cid: ChannelId) {
            self.cidRaw = cid.rawValue
            self.channelTypeRaw = (query.channelPayload?.type ?? cid.type).rawValue
            self.projectId = query.projectId
            self.parentCidRaw = query.parentCid?.rawValue
            self.topicCidRaw = query.topicCid?.rawValue
            self.name = query.channelPayload?.name
            self.description = query.channelPayload?.description
            self.imageURL = query.channelPayload?.imageURL
            self.isPublic = query.channelPayload?.isPublic
            self.saveMessage = query.channelPayload?.saveMessage
            self.members = Array(query.channelPayload?.members ?? []).sorted()
            self.invites = Array(query.channelPayload?.invites ?? []).sorted()
            self.coolDownDuration = query.channelPayload?.coolDownDuration
            self.filterWords = query.channelPayload?.filterWords
            self.gate = query.channelPayload?.gate
            self.mlsEnabled = query.channelPayload?.mlsEnabled ?? query.mlsEnabled
            self.e2eeInviteJoinMode = query.channelPayload?.e2eeInviteJoinMode
            self.commit = query.channelPayload?.commit
            self.welcome = query.channelPayload?.welcome
            self.epoch = query.channelPayload?.epoch
            self.ratchetTree = query.channelPayload?.ratchetTree
            self.groupInfo = query.channelPayload?.groupInfo
            self.welcomeTargetUserIds = query.channelPayload?.welcomeTargetUserIds
        }

        func toChannelQuery() -> ChannelQuery? {
            guard let cid = try? ChannelId(cid: cidRaw) else { return nil }
            let parentCid = parentCidRaw.flatMap { try? ChannelId(cid: $0) }
            let topicCid = topicCidRaw.flatMap { try? ChannelId(cid: $0) }
            var detail: ChannelEditDetailPayload
            if ChannelType(rawValue: channelTypeRaw) == .messaging {
                detail = ChannelEditDetailPayload(
                    type: .messaging,
                    name: name,
                    description: description,
                    imageURL: imageURL,
                    isPublic: isPublic,
                    saveMessage: saveMessage,
                    members: Set(members),
                    invites: Set(invites),
                    coolDownDuration: coolDownDuration,
                    filterWords: filterWords,
                    gate: gate
                )
                detail.cid = cid
            } else {
                detail = ChannelEditDetailPayload(
                    cid: cid,
                    name: name,
                    description: description,
                    imageURL: imageURL,
                    isPublic: isPublic,
                    saveMessage: saveMessage,
                    members: Set(members),
                    invites: Set(invites),
                    coolDownDuration: coolDownDuration,
                    filterWords: filterWords,
                    gate: gate
                )
            }
            // #6: Omit redundant bootstrap `commit` even when replaying pre-B05 persisted records.
            detail.commit = nil
            detail.welcome = welcome
            detail.epoch = epoch
            detail.ratchetTree = ratchetTree
            detail.groupInfo = groupInfo
            detail.welcomeTargetUserIds = welcomeTargetUserIds
            detail.mlsEnabled = mlsEnabled
            detail.e2eeInviteJoinMode = e2eeInviteJoinMode
            return ChannelQuery(
                channelPayload: detail,
                projectId: projectId,
                parentCid: parentCid,
                topicCid: topicCid,
                mlsEnabled: mlsEnabled
            )
        }
    }

    public struct PersistedEnablePayload: Codable, Equatable {
        public let commit: [UInt8]?
        public let welcome: [UInt8]
        public let ratchetTree: [UInt8]
        public let epoch: Int
        public let groupInfo: [UInt8]
        public let welcomeTargetUserIds: [String]?

        init(body: EnableEncryptionRequestBody) {
            self.commit = body.commit
            self.welcome = body.welcome
            self.ratchetTree = body.ratchetTree
            self.epoch = body.epoch
            self.groupInfo = body.groupInfo
            self.welcomeTargetUserIds = body.welcomeTargetUserIds
        }

        func toRequestBody() -> EnableEncryptionRequestBody {
            // #6: Omit redundant bootstrap `commit` even when replaying pre-B05 persisted records.
            EnableEncryptionRequestBody(
                commit: nil,
                welcome: Data(welcome),
                ratchetTree: Data(ratchetTree),
                epoch: epoch,
                groupInfo: Data(groupInfo),
                welcomeTargetUserIds: welcomeTargetUserIds
            )
        }
    }

    public enum PreparationPhase: String, Codable, Equatable {
        case preparing
        case stagedPreTransmit
    }

    public struct PreparationIntent: Codable, Equatable {
        public let cid: String
        public let kpScopeKey: String
        public let idempotencyKey: String
        public let intentFingerprint: String
        public let consumedKeyPackageBytes: [[UInt8]]
        public let welcomeTargetUserIds: [String]?
        public let createPayloadTemplate: PersistedCreateChannelPayload?
        public let phase: PreparationPhase
        public let expectedGroupId: Data?
        public let expectedRatchetTree: Data?
        public let expectedGroupInfo: Data?
        public let createdAtMs: Int64
    }

    public struct StagedBootstrap {
        public let cid: String
        public let kpScopeKey: String
        public let idempotencyKey: String
        public let intentFingerprint: String
        public let payload: Any
        public let expectedGroupInfo: Data
        public let expectedGroupId: Data
        public let expectedRatchetTree: Data
        public let transmittedCount: Int
        public let ownerId: String
        public let acceptedAwaitingLocalInstall: Bool
        public let acceptedEpoch: Int?
        public let needsCatchupSync: Bool
        public let startedAtMs: Int64
    }

    /// Computes a canonical SHA-256 logical creation intent fingerprint (`B02-IOS-11`) covering
    /// CID, channel type, project ID, parent CID, gate flag, MLS flag, sorted unique members,
    /// and sorted unique invites so a new create request with a different roster can NEVER replay
    /// an earlier persisted payload.
    public static func createIntentFingerprint(
        query: ChannelQuery,
        cid: ChannelId,
        canonicalProjectId: String
    ) -> String {
        let typeRaw = (query.channelPayload?.type ?? cid.type).rawValue
        let parentRaw = query.parentCid?.rawValue ?? ""
        let gateRaw = query.channelPayload?.gate.map { $0 ? "true" : "false" } ?? "nil"
        let mlsRaw = (query.channelPayload?.mlsEnabled ?? query.mlsEnabled).map { $0 ? "true" : "false" } ?? "nil"
        let members = Array(Set(query.channelPayload?.members ?? [])).sorted().joined(separator: ",")
        let invites = Array(Set(query.channelPayload?.invites ?? [])).sorted().joined(separator: ",")
        let modeSuffix = query.channelPayload?.e2eeInviteJoinMode.map { "|inviteJoinMode=\($0.rawValue)" } ?? ""
        let canonical = "v1|cid=\(cid.rawValue)|type=\(typeRaw)|project=\(canonicalProjectId)|parent=\(parentRaw)|gate=\(gateRaw)|mls=\(mlsRaw)|members=\(members)|invites=\(invites)\(modeSuffix)"
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func createIntentFingerprint(payload: PersistedCreateChannelPayload) -> String {
        let parentRaw = payload.parentCidRaw ?? ""
        let gateRaw = payload.gate.map { $0 ? "true" : "false" } ?? "nil"
        let mlsRaw = payload.mlsEnabled.map { $0 ? "true" : "false" } ?? "nil"
        let members = Array(Set(payload.members)).sorted().joined(separator: ",")
        let invites = Array(Set(payload.invites)).sorted().joined(separator: ",")
        let modeSuffix = payload.e2eeInviteJoinMode.map { "|inviteJoinMode=\($0.rawValue)" } ?? ""
        let canonical = "v1|cid=\(payload.cidRaw)|type=\(payload.channelTypeRaw)|project=\(payload.projectId)|parent=\(parentRaw)|gate=\(gateRaw)|mls=\(mlsRaw)|members=\(members)|invites=\(invites)\(modeSuffix)"
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private struct PersistedScopeKey: Codable, Hashable {
        let userId: String
        let deviceId: String
        let projectId: String
        let targetKey: String

        init(_ scope: ScopeKey) {
            self.userId = scope.userId
            self.deviceId = scope.deviceId
            self.projectId = scope.projectId
            self.targetKey = scope.targetKey
        }

        var scopeKey: ScopeKey {
            ScopeKey(userId: userId, deviceId: deviceId, projectId: projectId, targetKey: targetKey)
        }
    }

    private struct PersistedStagedRecord: Codable {
        let scope: PersistedScopeKey
        let cid: String
        let kpScopeKey: String
        let idempotencyKey: String
        let intentFingerprint: String?
        let expectedGroupInfo: Data
        let expectedGroupId: Data
        let expectedRatchetTree: Data
        let transmittedCount: Int
        let ownerId: String
        let acceptedAwaitingLocalInstall: Bool
        let acceptedEpoch: Int?
        let needsCatchupSync: Bool?
        let startedAtMs: Int64?
        let createPayload: PersistedCreateChannelPayload?
        let enablePayload: PersistedEnablePayload?
    }

    private struct PersistedPreparationRecord: Codable {
        let scope: PersistedScopeKey
        let intent: PreparationIntent
    }

    private struct CidLockKey: Hashable {
        let userId: String
        let deviceId: String
        let projectId: String
        let cid: String
    }

    private static let persistedStorageKey = "ermis_mls_staged_bootstraps_v1"
    private static let persistedPreparationKey = "ermis_mls_bootstrap_prep_intents_v1"

    private let lock = NSLock()
    private let defaults: UserDefaults?
    private var activeTokens: [ScopeKey: OperationToken] = [:]
    private var activeCidTokens: [CidLockKey: OperationToken] = [:]
    private var tokenCidKeys: [String: CidLockKey] = [:]
    private var stagedBootstraps: [ScopeKey: StagedBootstrap] = [:]
    private var preparationIntents: [ScopeKey: PreparationIntent] = [:]
    private var persistenceCorrupt: Bool = false

    /// Test-only fault-injection seam for observable persistence write failures (`B02-IOS-06`).
    var persistWriteHook: ((String, Data?) throws -> Void)?

    public var isPersistenceUnhealthy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return persistenceCorrupt
    }

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        loadPersistedLocked()
    }

    private func resolveCidLockKey(scope: ScopeKey, cid: String?) -> CidLockKey? {
        let resolved: String? = {
            if let cid, !cid.isEmpty { return cid }
            if let stagedCid = stagedBootstraps[scope]?.cid, !stagedCid.isEmpty { return stagedCid }
            if let idx = scope.targetKey.firstIndex(of: ":") {
                let tail = String(scope.targetKey[scope.targetKey.index(after: idx)...])
                if tail.contains(":") { return tail }
            }
            return nil
        }()
        return resolved.map {
            CidLockKey(userId: scope.userId, deviceId: scope.deviceId, projectId: scope.projectId, cid: $0)
        }
    }

    private func releaseTokenLocked(_ token: OperationToken) {
        if activeTokens[token.scope]?.id == token.id {
            activeTokens.removeValue(forKey: token.scope)
        }
        if let cidKey = tokenCidKeys.removeValue(forKey: token.id),
           activeCidTokens[cidKey]?.id == token.id {
            activeCidTokens.removeValue(forKey: cidKey)
        }
    }

    private func writePersistedLocked(key: String, data: Data?) throws {
        if let hook = persistWriteHook {
            try hook(key, data)
        }
        guard let defaults else { return }
        if let data {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    private func persistStagedLocked() throws {
        guard defaults != nil || persistWriteHook != nil else { return }
        var records: [PersistedStagedRecord] = []
        for (scope, staged) in stagedBootstraps {
            var createPayload: PersistedCreateChannelPayload?
            var enablePayload: PersistedEnablePayload?
            if let query = staged.payload as? ChannelQuery, let cid = try? ChannelId(cid: staged.cid) {
                createPayload = PersistedCreateChannelPayload(query: query, cid: cid)
            } else if let body = staged.payload as? EnableEncryptionRequestBody {
                enablePayload = PersistedEnablePayload(body: body)
            }
            records.append(
                PersistedStagedRecord(
                    scope: PersistedScopeKey(scope),
                    cid: staged.cid,
                    kpScopeKey: staged.kpScopeKey,
                    idempotencyKey: staged.idempotencyKey,
                    intentFingerprint: staged.intentFingerprint,
                    expectedGroupInfo: staged.expectedGroupInfo,
                    expectedGroupId: staged.expectedGroupId,
                    expectedRatchetTree: staged.expectedRatchetTree,
                    transmittedCount: staged.transmittedCount,
                    ownerId: staged.ownerId,
                    acceptedAwaitingLocalInstall: staged.acceptedAwaitingLocalInstall,
                    acceptedEpoch: staged.acceptedEpoch,
                    needsCatchupSync: staged.needsCatchupSync,
                    startedAtMs: staged.startedAtMs,
                    createPayload: createPayload,
                    enablePayload: enablePayload
                )
            )
        }
        if records.isEmpty {
            try writePersistedLocked(key: Self.persistedStorageKey, data: nil)
        } else {
            let encoded = try JSONEncoder().encode(records)
            try writePersistedLocked(key: Self.persistedStorageKey, data: encoded)
        }
    }

    private func persistPreparationIntentsLocked() throws {
        guard defaults != nil || persistWriteHook != nil else { return }
        let records = preparationIntents.map { PersistedPreparationRecord(scope: PersistedScopeKey($0.key), intent: $0.value) }
        if records.isEmpty {
            try writePersistedLocked(key: Self.persistedPreparationKey, data: nil)
        } else {
            let encoded = try JSONEncoder().encode(records)
            try writePersistedLocked(key: Self.persistedPreparationKey, data: encoded)
        }
    }

    private func loadPersistedLocked() {
        guard let defaults else { return }
        if let rawStaged = defaults.object(forKey: Self.persistedStorageKey) {
            guard let data = rawStaged as? Data,
                  let records = try? JSONDecoder().decode([PersistedStagedRecord].self, from: data) else {
                persistenceCorrupt = true
                return
            }
            for rec in records {
                let reconstructedPayload: Any
                let derivedFingerprint: String
                if let create = rec.createPayload {
                    guard let query = create.toChannelQuery() else {
                        persistenceCorrupt = true
                        return
                    }
                    reconstructedPayload = query
                    derivedFingerprint = rec.intentFingerprint?.isEmpty == false
                        ? (rec.intentFingerprint ?? "")
                        : Self.createIntentFingerprint(payload: create)
                } else if let enable = rec.enablePayload {
                    reconstructedPayload = enable.toRequestBody()
                    derivedFingerprint = rec.intentFingerprint ?? ""
                } else {
                    reconstructedPayload = rec.cid
                    derivedFingerprint = rec.intentFingerprint ?? ""
                }
                stagedBootstraps[rec.scope.scopeKey] = StagedBootstrap(
                    cid: rec.cid,
                    kpScopeKey: rec.kpScopeKey,
                    idempotencyKey: rec.idempotencyKey,
                    intentFingerprint: derivedFingerprint,
                    payload: reconstructedPayload,
                    expectedGroupInfo: rec.expectedGroupInfo,
                    expectedGroupId: rec.expectedGroupId,
                    expectedRatchetTree: rec.expectedRatchetTree,
                    transmittedCount: rec.transmittedCount,
                    ownerId: rec.ownerId,
                    acceptedAwaitingLocalInstall: rec.acceptedAwaitingLocalInstall,
                    acceptedEpoch: rec.acceptedEpoch,
                    needsCatchupSync: rec.needsCatchupSync ?? false,
                    startedAtMs: rec.startedAtMs ?? Int64(Date().timeIntervalSince1970 * 1000.0)
                )
            }
        }
        if let rawPrep = defaults.object(forKey: Self.persistedPreparationKey) {
            guard let data = rawPrep as? Data,
                  let records = try? JSONDecoder().decode([PersistedPreparationRecord].self, from: data) else {
                persistenceCorrupt = true
                return
            }
            for rec in records {
                preparationIntents[rec.scope.scopeKey] = rec.intent
            }
        }
    }

    public func tryBegin(scope: ScopeKey, cid: String? = nil) -> OperationToken? {
        lock.lock()
        defer { lock.unlock() }
        if activeTokens[scope] != nil { return nil }
        let cidKey = resolveCidLockKey(scope: scope, cid: cid)
        if let cidKey, activeCidTokens[cidKey] != nil { return nil }
        let token = OperationToken(scope: scope, id: UUID().uuidString)
        activeTokens[scope] = token
        if let cidKey {
            activeCidTokens[cidKey] = token
            tokenCidKeys[token.id] = cidKey
        }
        return token
    }

    public func releaseInFlight(_ token: OperationToken) {
        lock.lock()
        defer { lock.unlock() }
        releaseTokenLocked(token)
    }

    public func isOwner(_ token: OperationToken) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeTokens[token.scope]?.id == token.id
    }

    public func getStaged(scope: ScopeKey) -> StagedBootstrap? {
        lock.lock()
        defer { lock.unlock() }
        return stagedBootstraps[scope]
    }

    public func hasStaged(scope: ScopeKey) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stagedBootstraps[scope] != nil
    }

    public func getPreparationIntent(scope: ScopeKey) -> PreparationIntent? {
        lock.lock()
        defer { lock.unlock() }
        return preparationIntents[scope]
    }

    public func hasPreparationIntent(scope: ScopeKey) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return preparationIntents[scope] != nil
    }

    /// Persists a recoverable pre-preparation intent BEFORE native MLS staging touches SQLite
    /// (`B02-IOS-06`). If persistence throws, in-memory state rolls back cleanly so native staging
    /// never starts without durable recovery evidence.
    public func beginPreparationIntent(
        token: OperationToken,
        cid: String,
        kpScopeKey: String,
        idempotencyKey: String,
        intentFingerprint: String = "",
        consumedKeyPackageBytes: [[UInt8]],
        welcomeTargetUserIds: [String]? = nil,
        createQuery: ChannelQuery? = nil
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !persistenceCorrupt else {
            throw ClientError.Unexpected("mls_bootstrap_persistence_corrupt")
        }
        guard activeTokens[token.scope]?.id == token.id else {
            throw ClientError.Unexpected("mls_bootstrap_ownership_lost")
        }
        let template: PersistedCreateChannelPayload? = {
            guard let createQuery, let parsedCid = try? ChannelId(cid: cid) else { return nil }
            return PersistedCreateChannelPayload(query: createQuery, cid: parsedCid)
        }()
        let previous = preparationIntents[token.scope]
        let intent = PreparationIntent(
            cid: cid,
            kpScopeKey: kpScopeKey,
            idempotencyKey: idempotencyKey,
            intentFingerprint: intentFingerprint,
            consumedKeyPackageBytes: consumedKeyPackageBytes,
            welcomeTargetUserIds: welcomeTargetUserIds,
            createPayloadTemplate: template,
            phase: .preparing,
            expectedGroupId: nil,
            expectedRatchetTree: nil,
            expectedGroupInfo: nil,
            createdAtMs: Int64(Date().timeIntervalSince1970 * 1000.0)
        )
        preparationIntents[token.scope] = intent
        do {
            try persistPreparationIntentsLocked()
        } catch {
            if let previous {
                preparationIntents[token.scope] = previous
            } else {
                preparationIntents.removeValue(forKey: token.scope)
            }
            throw error
        }
    }

    /// Records the exact staged native candidate identity on the preparation intent prior to
    /// promoting it to a transmitted `StagedBootstrap` (`B02-IOS-06`).
    public func recordStagedPreTransmit(
        token: OperationToken,
        expectedGroupId: Data,
        expectedRatchetTree: Data,
        expectedGroupInfo: Data
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !persistenceCorrupt else {
            throw ClientError.Unexpected("mls_bootstrap_persistence_corrupt")
        }
        guard activeTokens[token.scope]?.id == token.id,
              let existing = preparationIntents[token.scope] else {
            throw ClientError.Unexpected("mls_bootstrap_ownership_lost")
        }
        let updated = PreparationIntent(
            cid: existing.cid,
            kpScopeKey: existing.kpScopeKey,
            idempotencyKey: existing.idempotencyKey,
            intentFingerprint: existing.intentFingerprint,
            consumedKeyPackageBytes: existing.consumedKeyPackageBytes,
            welcomeTargetUserIds: existing.welcomeTargetUserIds,
            createPayloadTemplate: existing.createPayloadTemplate,
            phase: .stagedPreTransmit,
            expectedGroupId: expectedGroupId,
            expectedRatchetTree: expectedRatchetTree,
            expectedGroupInfo: expectedGroupInfo,
            createdAtMs: existing.createdAtMs
        )
        preparationIntents[token.scope] = updated
        do {
            try persistPreparationIntentsLocked()
        } catch {
            preparationIntents[token.scope] = existing
            throw error
        }
    }

    /// Clears a preparation intent ONLY after proven safe cleanup or proven absence (`B02-IOS-06`).
    public func clearPreparationIntent(_ token: OperationToken) throws {
        lock.lock()
        defer { lock.unlock() }
        guard activeTokens[token.scope]?.id == token.id else {
            throw ClientError.Unexpected("mls_bootstrap_ownership_lost")
        }
        let previous = preparationIntents.removeValue(forKey: token.scope)
        guard previous != nil else { return }
        do {
            try persistPreparationIntentsLocked()
        } catch {
            preparationIntents[token.scope] = previous
            throw error
        }
    }

    /// Atomically persists a `StagedBootstrap` prior to transmission (`B02-IOS-06`, `B02-IOS-11`).
    /// If durable persistence fails, rolls back in-memory `stagedBootstraps`, preserves any existing
    /// `preparationIntent`, and throws so callers never transmit without durable recovery evidence.
    public func recordStagedTransmissionOrThrow(
        token: OperationToken,
        cid: String,
        kpScopeKey: String,
        idempotencyKey: String,
        intentFingerprint: String = "",
        payload: Any,
        expectedGroupInfo: Data,
        expectedGroupId: Data,
        expectedRatchetTree: Data = Data(),
        startedAtMs: Int64? = nil
    ) throws -> StagedBootstrap {
        lock.lock()
        defer { lock.unlock() }
        guard !persistenceCorrupt else {
            throw ClientError.Unexpected("mls_bootstrap_persistence_corrupt")
        }
        guard activeTokens[token.scope]?.id == token.id else {
            throw ClientError.Unexpected("mls_bootstrap_ownership_lost")
        }
        let cidKey = CidLockKey(
            userId: token.scope.userId,
            deviceId: token.scope.deviceId,
            projectId: token.scope.projectId,
            cid: cid
        )
        if let existingCidOwner = activeCidTokens[cidKey], existingCidOwner.id != token.id {
            throw ClientError.Unexpected("mls_bootstrap_ownership_lost")
        }
        activeCidTokens[cidKey] = token
        tokenCidKeys[token.id] = cidKey
        let previousStaged = stagedBootstraps[token.scope]
        let prevCount = previousStaged?.transmittedCount ?? 0
        let createdMs = startedAtMs
            ?? previousStaged?.startedAtMs
            ?? preparationIntents[token.scope]?.createdAtMs
            ?? Int64(Date().timeIntervalSince1970 * 1000.0)
        let staged = StagedBootstrap(
            cid: cid,
            kpScopeKey: kpScopeKey,
            idempotencyKey: idempotencyKey,
            intentFingerprint: intentFingerprint,
            payload: payload,
            expectedGroupInfo: expectedGroupInfo,
            expectedGroupId: expectedGroupId,
            expectedRatchetTree: expectedRatchetTree,
            transmittedCount: prevCount + 1,
            ownerId: token.id,
            acceptedAwaitingLocalInstall: false,
            acceptedEpoch: nil,
            needsCatchupSync: false,
            startedAtMs: createdMs
        )
        stagedBootstraps[token.scope] = staged
        do {
            try persistStagedLocked()
        } catch {
            if let previousStaged {
                stagedBootstraps[token.scope] = previousStaged
            } else {
                stagedBootstraps.removeValue(forKey: token.scope)
            }
            throw error
        }
        // Only retire preparation intent AFTER stagedBootstraps persisted durably!
        if preparationIntents.removeValue(forKey: token.scope) != nil {
            try? persistPreparationIntentsLocked()
        }
        return staged
    }

    public func recordStagedTransmission(
        token: OperationToken,
        cid: String,
        kpScopeKey: String,
        idempotencyKey: String,
        intentFingerprint: String = "",
        payload: Any,
        expectedGroupInfo: Data,
        expectedGroupId: Data,
        expectedRatchetTree: Data = Data()
    ) -> Bool {
        (try? recordStagedTransmissionOrThrow(
            token: token,
            cid: cid,
            kpScopeKey: kpScopeKey,
            idempotencyKey: idempotencyKey,
            intentFingerprint: intentFingerprint,
            payload: payload,
            expectedGroupInfo: expectedGroupInfo,
            expectedGroupId: expectedGroupId,
            expectedRatchetTree: expectedRatchetTree
        )) != nil
    }

    public func recordStagedRetry(_ token: OperationToken) -> StagedBootstrap? {
        lock.lock()
        defer { lock.unlock() }
        guard !persistenceCorrupt,
              activeTokens[token.scope]?.id == token.id,
              let existing = stagedBootstraps[token.scope] else { return nil }
        let updated = StagedBootstrap(
            cid: existing.cid,
            kpScopeKey: existing.kpScopeKey,
            idempotencyKey: existing.idempotencyKey,
            intentFingerprint: existing.intentFingerprint,
            payload: existing.payload,
            expectedGroupInfo: existing.expectedGroupInfo,
            expectedGroupId: existing.expectedGroupId,
            expectedRatchetTree: existing.expectedRatchetTree,
            transmittedCount: existing.transmittedCount + 1,
            ownerId: token.id,
            acceptedAwaitingLocalInstall: existing.acceptedAwaitingLocalInstall,
            acceptedEpoch: existing.acceptedEpoch,
            needsCatchupSync: existing.needsCatchupSync,
            startedAtMs: existing.startedAtMs
        )
        stagedBootstraps[token.scope] = updated
        do {
            try persistStagedLocked()
        } catch {
            stagedBootstraps[token.scope] = existing
            return nil
        }
        return updated
    }

    /// Marks an authoritatively accepted bootstrap whose local merge/DB save failed (`B02-IOS-06`).
    /// Durably retains the staged candidate and operation identity while releasing in-flight
    /// ownership so retry installs locally without consuming another KP or resubmitting HTTP.
    public func markAcceptedAwaitingLocalInstall(
        _ token: OperationToken,
        acceptedEpoch: Int,
        needsCatchupSync: Bool = false
    ) -> StagedBootstrap? {
        lock.lock()
        defer { lock.unlock() }
        guard activeTokens[token.scope]?.id == token.id,
              let existing = stagedBootstraps[token.scope] else { return nil }
        let updated = StagedBootstrap(
            cid: existing.cid,
            kpScopeKey: existing.kpScopeKey,
            idempotencyKey: existing.idempotencyKey,
            intentFingerprint: existing.intentFingerprint,
            payload: existing.payload,
            expectedGroupInfo: existing.expectedGroupInfo,
            expectedGroupId: existing.expectedGroupId,
            expectedRatchetTree: existing.expectedRatchetTree,
            transmittedCount: existing.transmittedCount,
            ownerId: token.id,
            acceptedAwaitingLocalInstall: true,
            acceptedEpoch: acceptedEpoch,
            needsCatchupSync: needsCatchupSync || existing.needsCatchupSync,
            startedAtMs: existing.startedAtMs
        )
        stagedBootstraps[token.scope] = updated
        releaseTokenLocked(token)
        try? persistStagedLocked()
        return updated
    }

    public func complete(_ token: OperationToken) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeTokens[token.scope]?.id == token.id else { return false }
        let previousStaged = stagedBootstraps.removeValue(forKey: token.scope)
        let previousPrep = preparationIntents.removeValue(forKey: token.scope)
        releaseTokenLocked(token)
        do {
            try persistStagedLocked()
            if previousPrep != nil {
                try persistPreparationIntentsLocked()
            }
        } catch {
            if let previousStaged { stagedBootstraps[token.scope] = previousStaged }
            if let previousPrep { preparationIntents[token.scope] = previousPrep }
            return false
        }
        return true
    }

    /// Read-only predicate matching `handleTransmissionFailure` so callers can execute exact-
    /// candidate cleanup WHILE `token` ownership is still held (`B02-IOS-02`).
    public func canDeleteOnDefiniteFirstFailure(
        _ token: OperationToken,
        isDefinitePreCommit4xx: Bool
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeTokens[token.scope]?.id == token.id,
              let staged = stagedBootstraps[token.scope] else { return false }
        return isDefinitePreCommit4xx && staged.transmittedCount == 1 && !staged.acceptedAwaitingLocalInstall
    }

    /// Returns `true` ONLY when `token` owns the operation, `isDefinitePreCommit4xx` is true, AND
    /// this was transmission #1 (`transmittedCount == 1`). Retries of previously ambiguous
    /// bootstraps NEVER authorize deleting the local MLS group!
    public func handleTransmissionFailure(
        _ token: OperationToken,
        isDefinitePreCommit4xx: Bool
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeTokens[token.scope]?.id == token.id else { return false }
        let staged = stagedBootstraps[token.scope]
        let canDeleteLocalGroup = isDefinitePreCommit4xx
            && staged != nil
            && staged?.transmittedCount == 1
            && staged?.acceptedAwaitingLocalInstall != true
        if canDeleteLocalGroup {
            stagedBootstraps.removeValue(forKey: token.scope)
            try? persistStagedLocked()
        }
        releaseTokenLocked(token)
        return canDeleteLocalGroup
    }

    /// Clears only in-flight active tokens during runtime reset while preserving durably staged
    /// bootstraps and preparation intents so native pending commits remain reconcilable after
    /// restart (`B02-IOS-06`).
    public func clearActiveInFlightOnly() {
        lock.lock()
        defer { lock.unlock() }
        activeTokens.removeAll()
        activeCidTokens.removeAll()
        tokenCidKeys.removeAll()
    }

    /// Clears persisted staged bootstraps and preparation intents belonging to `userId` (used on
    /// explicit user purge).
    public func clearPersisted(userId: String?) {
        lock.lock()
        defer { lock.unlock() }
        activeTokens.removeAll()
        activeCidTokens.removeAll()
        tokenCidKeys.removeAll()
        if let userId, !userId.isEmpty {
            stagedBootstraps = stagedBootstraps.filter { $0.key.userId != userId }
            preparationIntents = preparationIntents.filter { $0.key.userId != userId }
        } else {
            stagedBootstraps.removeAll()
            preparationIntents.removeAll()
            persistenceCorrupt = false
        }
        try? persistStagedLocked()
        try? persistPreparationIntentsLocked()
    }

    public func clearInMemoryState() {
        clearPersisted(userId: nil)
    }

    public enum VerificationOutcome: Equatable {
        case acceptedEpoch1
        case acceptedAdvancedEpoch
        case provenCompetingWinner
        case pending
    }

    /// Ephemerally runs OpenMLS's full `joinExternalWithPolicy` verification on an in-memory
    /// scratch `Provider()` so EVERY node signature, parent hash, `GroupInfo` Ed25519 signer
    /// signature, and `tree_hash == group_context.tree_hash` is cryptographically checked without
    /// touching or mutating the persistent SQLite MLS provider (`B02-RS-07` / `B02-AND-09`).
    private static func verifyGroupInfoCryptographically(_ groupInfo: Data) -> Bool {
        do {
            let scratchProvider = Provider()
            let probeIdentity = try Identity(
                provider: scratchProvider,
                userId: "b02-group-info-verify-probe"
            )
            _ = try joinExternalWithPolicy(
                provider: scratchProvider,
                identity: probeIdentity,
                groupInfo: groupInfo,
                ratchetTree: nil,
                allowExpiredTreeLeaves: true
            )
            return true
        } catch {
            return false
        }
    }

    /// Cryptographically verifies Bellboy's authoritative `GroupInfo` response against our staged
    /// epoch-1 candidate (`B02-AND-09` / `B02-RS-07` / `B02-RS-15`):
    /// - NEVER relies on CID-derived `group_id` equality alone (competing creators share CID bytes).
    /// - Supports Bellboy's real generation-0 response where JSON `group_id` is `nil`, while
    ///   requiring non-empty matching `serverGroupId` for `serverGroupGeneration > 0`.
    /// - Runs full OpenMLS cryptographic verification (`GroupInfo` signature + `RatchetTree` +
    ///   `tree_hash`) before making ownership decisions.
    /// - Superseding generations (`serverGroupGeneration > 0`) return `.pending` (never destructive
    ///   bootstrap cleanup; handled through generation-recovery contract).
    /// - At epoch 1: requires exact `serverGroupInfo == expectedGroupInfo`.
    /// - At advanced epoch >= 2: verifies Leaf 0's `(encryptionKey, signatureKey)` matches our
    ///   staged candidate's post-commit Leaf 0 keys (RFC 9420 §12.1.2); changed/absent Leaf 0
    ///   returns `.pending` (never destructive deletion).
    public static func verifyAuthoritativeGroupInfo(
        serverGroupInfo: Data?,
        serverGroupId: Data?,
        serverEpoch: Int,
        serverGroupGeneration: Int,
        isStale: Bool,
        expectedGroupInfo: Data
    ) -> VerificationOutcome {
        guard !isStale,
              serverEpoch >= 1,
              serverGroupGeneration >= 0,
              let serverGroupInfo, !serverGroupInfo.isEmpty,
              !expectedGroupInfo.isEmpty,
              let expectedParsed = MlsGroupInfoTlsInspector.inspect(expectedGroupInfo),
              let serverParsed = MlsGroupInfoTlsInspector.inspect(serverGroupInfo) else {
            return .pending
        }
        guard serverParsed.epoch == UInt64(serverEpoch) else {
            return .pending
        }
        if serverGroupGeneration > 0 {
            // Nonzero generation requires canonical wire group_id matching signed GroupInfo,
            // and superseding generations MUST NOT trigger destructive bootstrap deletion!
            guard let serverGroupId, !serverGroupId.isEmpty, serverGroupId == serverParsed.groupId else {
                return .pending
            }
            return .pending
        }
        if let serverGroupId, !serverGroupId.isEmpty, serverGroupId != serverParsed.groupId {
            return .pending
        }
        // Full cryptographic verification of GroupInfo signature + RatchetTree + tree_hash
        guard verifyGroupInfoCryptographically(serverGroupInfo) else {
            return .pending
        }
        let leaf0Match: Bool? = {
            if case let .occupied(expEnc, expSig) = expectedParsed.leaf0,
               case let .occupied(srvEnc, srvSig) = serverParsed.leaf0 {
                return expEnc == srvEnc && expSig == srvSig
            }
            return nil
        }()
        if serverEpoch == 1 {
            // B02-RS-21 parity: A valid signed generation-0 GroupInfo for an UNRELATED CID MUST
            // fail closed as `.pending` — NEVER trigger competing-winner deletion!
            if serverParsed.groupId != expectedParsed.groupId {
                return .pending
            }
            if serverGroupInfo == expectedGroupInfo {
                return leaf0Match == false ? .pending : .acceptedEpoch1
            }
            // Inconsistent: identical Leaf 0 at epoch 1 with different GroupInfo bytes -> fail closed
            if leaf0Match == true {
                return .pending
            }
            return .provenCompetingWinner
        }
        // Advanced epoch >= 2 with generation == 0:
        // Only treat matching groupId + Leaf 0 keys as proven acceptance; if groupId differs or
        // Leaf 0 changed/absent at an advanced epoch, keep outcome `.pending` rather than
        // destructively deleting our group.
        guard serverParsed.groupId == expectedParsed.groupId else {
            return .pending
        }
        switch leaf0Match {
        case true?:
            return .acceptedAdvancedEpoch
        case false?, nil:
            return .pending
        }
    }
}

/// Bounds-checked RFC 9420 §6 / §12.4.3 / §12.4.3.3 TLS inspector for `MLSMessage(GroupInfo)`.
public enum MlsGroupInfoTlsInspector {
    public enum Leaf0State: Equatable {
        case ratchetTreeAbsent
        case blank
        case occupied(encryptionKey: Data, signatureKey: Data)
    }

    public struct Inspection: Equatable {
        public let cipherSuite: UInt16
        public let groupId: Data
        public let epoch: UInt64
        public let leaf0: Leaf0State
    }

    public static func inspect(_ data: Data) -> Inspection? {
        var cursor = Cursor(bytes: Array(data))
        // MLSMessage: version (0x0001) + wire_format (0x0004 = mls_group_info)
        guard let msgVersion = cursor.readUInt16(), msgVersion == 0x0001,
              let wireFormat = cursor.readUInt16(), wireFormat == 0x0004 else {
            return nil
        }
        // GroupContext: version + cipher_suite + group_id<V> + epoch + tree_hash<V> + confirmed_transcript_hash<V> + extensions<V>
        guard let ctxVersion = cursor.readUInt16(), ctxVersion == 0x0001,
              let cipherSuite = cursor.readUInt16(),
              let groupId = cursor.readVLBytes(), !groupId.isEmpty,
              let epoch = cursor.readUInt64(),
              cursor.readVLBytes() != nil, // tree_hash
              cursor.readVLBytes() != nil, // confirmed_transcript_hash
              cursor.readVLBytes() != nil  // group_context extensions
        else {
            return nil
        }
        // GroupInfo.extensions<V>
        guard let giExtensionsBytes = cursor.readVLBytes() else { return nil }
        // GroupInfo.confirmation_tag<V> + signer (u32) + signature<V>, exact EOF
        guard cursor.readVLBytes() != nil,
              cursor.readUInt32() != nil,
              let signature = cursor.readVLBytes(), !signature.isEmpty,
              cursor.isAtEnd else {
            return nil
        }

        // Parse GroupInfo extensions looking for ratchet_tree (extension_type = 0x0002)
        var extCursor = Cursor(bytes: giExtensionsBytes)
        var leaf0: Leaf0State = .ratchetTreeAbsent
        while !extCursor.isAtEnd {
            guard let extType = extCursor.readUInt16(),
                  let extData = extCursor.readVLBytes() else {
                return nil
            }
            if extType == 0x0002 {
                guard let parsedLeaf0 = parseLeaf0FromRatchetTree(extData) else { return nil }
                leaf0 = parsedLeaf0
            }
        }
        return Inspection(
            cipherSuite: cipherSuite,
            groupId: Data(groupId),
            epoch: epoch,
            leaf0: leaf0
        )
    }

    private static func parseLeaf0FromRatchetTree(_ extData: [UInt8]) -> Leaf0State? {
        var outer = Cursor(bytes: extData)
        guard let treeVec = outer.readVLBytes(), outer.isAtEnd else { return nil }
        var inner = Cursor(bytes: treeVec)
        guard let present = inner.readUInt8() else { return nil }
        switch present {
        case 0:
            return .blank
        case 1:
            guard let nodeType = inner.readUInt8(), nodeType == 1,
                  let encKey = inner.readVLBytes(), !encKey.isEmpty,
                  let sigKey = inner.readVLBytes(), !sigKey.isEmpty else {
                return nil
            }
            return .occupied(encryptionKey: Data(encKey), signatureKey: Data(sigKey))
        default:
            return nil
        }
    }

    private struct Cursor {
        let bytes: [UInt8]
        var offset: Int = 0
        var isAtEnd: Bool { offset == bytes.count }

        mutating func readUInt8() -> UInt8? {
            guard offset + 1 <= bytes.count else { return nil }
            let v = bytes[offset]
            offset += 1
            return v
        }

        mutating func readUInt16() -> UInt16? {
            guard offset + 2 <= bytes.count else { return nil }
            let v = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
            offset += 2
            return v
        }

        mutating func readUInt32() -> UInt32? {
            guard offset + 4 <= bytes.count else { return nil }
            var v: UInt32 = 0
            for i in 0..<4 { v = (v << 8) | UInt32(bytes[offset + i]) }
            offset += 4
            return v
        }

        mutating func readUInt64() -> UInt64? {
            guard offset + 8 <= bytes.count else { return nil }
            var v: UInt64 = 0
            for i in 0..<8 { v = (v << 8) | UInt64(bytes[offset + i]) }
            offset += 8
            return v
        }

        mutating func readVLBytes() -> [UInt8]? {
            guard let b0 = readUInt8() else { return nil }
            let prefix = b0 >> 6
            let length: Int
            switch prefix {
            case 0:
                length = Int(b0 & 0x3f)
            case 1:
                guard let b1 = readUInt8() else { return nil }
                length = (Int(b0 & 0x3f) << 8) | Int(b1)
            case 2:
                guard let b1 = readUInt8(), let b2 = readUInt8(), let b3 = readUInt8() else { return nil }
                let raw = (UInt32(b0 & 0x3f) << 24) | (UInt32(b1) << 16) | (UInt32(b2) << 8) | UInt32(b3)
                length = Int(raw)
            default:
                return nil
            }
            guard length >= 0, offset + length <= bytes.count else { return nil }
            let slice = Array(bytes[offset..<(offset + length)])
            offset += length
            return slice
        }
    }
}

/// Durable per-(account, device, cid) terminal `403 mls_device_unauthorized` fence (`B2-42`).
struct E2eeMlsTerminalDeviceUnauthorizedRecord: Codable, Equatable {
    let cid: String
    let deviceId: String
    let operationId: String?
    let recordedAtMs: Int64
}

/// Persists terminal `403 mls_device_unauthorized` fences durably in `UserDefaults`, keyed by
/// `(accountDigest, deviceDigest, cidDigest)`. Never cleared on ordinary project switches; cleared
/// ONLY by explicit authorized reconciliation (`clear(cid:)`). Fails closed on decode corruption.
final class E2eeMlsTerminalDeviceUnauthorizedStore {
    private static let keyPrefix = "ermis_mls_terminal_device_unauthorized_v1:"
    private let lock = NSLock()
    private let defaults: UserDefaults
    private var inMemoryFencedKeys: Set<String> = []

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    private static func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func storageKey(userId: String?, deviceId: String?, cid: String) -> String {
        let acct = sha256Hex(userId ?? "missing-account")
        let dev = sha256Hex(deviceId ?? "missing-device")
        let cidHash = sha256Hex(cid)
        return "\(keyPrefix)\(acct):\(dev):\(cidHash)"
    }

    func mark(userId: String?, deviceId: String?, cid: String, operationId: String?) {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.storageKey(userId: userId, deviceId: deviceId, cid: cid)
        inMemoryFencedKeys.insert(key)
        let record = E2eeMlsTerminalDeviceUnauthorizedRecord(
            cid: cid,
            deviceId: deviceId ?? "",
            operationId: operationId,
            recordedAtMs: Int64(Date().timeIntervalSince1970 * 1000.0)
        )
        if let encoded = try? JSONEncoder().encode(record) {
            defaults.set(encoded, forKey: key)
        }
    }

    /// Returns `true` when fenced in memory OR durably persisted in UserDefaults (failing closed
    /// on corrupt persisted bytes rather than silently allowing automatic retries!).
    func isFenced(userId: String?, deviceId: String?, cid: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.storageKey(userId: userId, deviceId: deviceId, cid: cid)
        if inMemoryFencedKeys.contains(key) {
            return true
        }
        guard let raw = defaults.object(forKey: key) else {
            return false
        }
        guard let data = raw as? Data,
              let record = try? JSONDecoder().decode(E2eeMlsTerminalDeviceUnauthorizedRecord.self, from: data),
              record.cid == cid else {
            // Corrupt/unreadable durable fence -> fail closed (`true`)!
            inMemoryFencedKeys.insert(key)
            return true
        }
        inMemoryFencedKeys.insert(key)
        return true
    }

    func loadRecord(userId: String?, deviceId: String?, cid: String) -> E2eeMlsTerminalDeviceUnauthorizedRecord? {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.storageKey(userId: userId, deviceId: deviceId, cid: cid)
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(E2eeMlsTerminalDeviceUnauthorizedRecord.self, from: data)
    }

    func clear(userId: String?, deviceId: String?, cid: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let cid {
            let key = Self.storageKey(userId: userId, deviceId: deviceId, cid: cid)
            inMemoryFencedKeys.remove(key)
            defaults.removeObject(forKey: key)
        } else {
            inMemoryFencedKeys.removeAll()
            let acctPrefix = "\(Self.keyPrefix)\(Self.sha256Hex(userId ?? "missing-account")):"
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(acctPrefix) {
                defaults.removeObject(forKey: key)
            }
        }
    }

    func clearInMemoryOnly() {
        lock.lock()
        defer { lock.unlock() }
        inMemoryFencedKeys.removeAll()
    }
}
