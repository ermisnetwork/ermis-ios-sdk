//
// Copyright 2025 Ermis Inc.
//

import Foundation
import open_mls_ios
import CoreData
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif

private enum E2eeSyncApplyError: LocalizedError {
    case missingAccount
    case missingCiphertext(messageId: String)
    case missingMember
    case missingProtocolPayload(type: MLSProtocolType)
    case epochMismatch(local: UInt64, event: Int)
    case invalidCommit(reason: String)
    case unsupportedEvent(type: String)

    var errorDescription: String? {
        switch self {
        case .missingAccount:
            return "The E2EE sync event has no active account."
        case .missingCiphertext(let messageId):
            return "Application message \(messageId) has no MLS ciphertext."
        case .missingMember:
            return "Member removal event has no member payload."
        case .missingProtocolPayload(let type):
            return "MLS protocol event \(type.rawValue) is missing required bytes."
        case .epochMismatch(let local, let event):
            return "MLS epoch mismatch: local=\(local), event=\(event)."
        case .invalidCommit(let reason):
            return "Invalid MLS commit event: \(reason)."
        case .unsupportedEvent(let type):
            return "Unsupported E2EE sync event: \(type)."
        }
    }

    var repairCategory: String {
        switch self {
        case .missingAccount: return "missing_account"
        case .missingCiphertext: return "missing_ciphertext"
        case .missingMember: return "missing_member"
        case .missingProtocolPayload: return "missing_protocol_payload"
        case .epochMismatch: return "epoch_mismatch"
        case .invalidCommit: return "invalid_commit"
        case .unsupportedEvent: return "unsupported_event"
        }
    }
}

enum E2eeMessageEpochRecoveryError: LocalizedError {
    case ownerReleased
    case invalidRejection
    case scopeStillBehind(local: UInt64, required: Int64)
    case scopeNotReady(cid: String)

    var errorDescription: String? {
        switch self {
        case .ownerReleased:
            return "The E2EE repository was released during epoch recovery."
        case .invalidRejection:
            return "The epoch-stale rejection cannot safely rebind this message intent."
        case .scopeStillBehind(let local, let required):
            return "E2EE scope sync finished below the required epoch (local=\(local), required=\(required))."
        case .scopeNotReady(let cid):
            return "The E2EE scope is not safe for message re-encryption: \(cid)."
        }
    }
}

struct E2eeMlsRebootstrapCheckpoint: Codable, Equatable {
    let cid: String
    let providerPath: String
    let completeBody: CompleteMlsRebootstrapRequestBody
}

struct E2eeMlsRebootstrapClaimIntent: Codable, Equatable {
    let cid: String
    let operationKey: String
    let expectedGeneration: Int
    let expectedEpoch: Int
    let protocolVersion: Int

    func matches(cid: String, state: MlsGenerationStatePayload) -> Bool {
        self.cid == cid
            && expectedGeneration == state.groupGeneration
            && expectedEpoch == state.currentEpoch
            && protocolVersion == MlsRebootstrapCapabilityPayload.currentProtocolVersion
    }
}

/// A health-check/pong proves only that the socket is alive. It must never trigger a full
/// history sync because pongs arrive periodically while the connection is healthy. Catch-up is
/// tied to the public transition into `connected`, which is emitted once per connect/reconnect.
enum E2eeFullSyncTriggerPolicy {
    static func shouldRunFullSync(for event: any Event) -> Bool {
        guard let connection = event as? ConnectionStatusUpdated else { return false }
        return connection.connectionStatus == .connected
    }
}

/// Classifies a durable commit against the OpenMLS provider epoch without mutating either store.
///
/// A lower target epoch is historical: the provider has already advanced beyond it, so replaying
/// the commit is impossible and blocking the scope would deadlock migration/recovery forever. A
/// higher non-adjacent target is a real gap and remains scope-blocking.
enum E2eeCommitEpochAction: Equatable {
    case supersedeHistorical
    case finalizeActive
    case processNext
    case blockGap

    static func resolve(localEpoch: UInt64, targetEpoch: UInt64) -> Self {
        if targetEpoch < localEpoch {
            return .supersedeHistorical
        }
        if targetEpoch == localEpoch {
            return .finalizeActive
        }
        let next = localEpoch.addingReportingOverflow(1)
        if !next.overflow, targetEpoch == next.partialValue {
            return .processNext
        }
        return .blockGap
    }

    /// Returns `true` when an incoming `external_commit` carries a stale/already-active epoch
    /// (`eventEpoch <= localEpoch`) and does not represent an in-progress local join receipt.
    /// Ignoring/superseding such envelopes prevents replayed external commits from wedging
    /// a healthy MLS session in repairing/epoch_gap state.
    static func isStaleExternalCommit(
        protocolType: MLSProtocolType,
        localEpoch: UInt64,
        eventEpoch: Int,
        hasDurableProof: Bool,
        receiptMatches: Bool,
        isOwnCommit: Bool,
        isOperationalGroup: Bool
    ) -> Bool {
        guard protocolType == .externalCommit,
              isOperationalGroup,
              !hasDurableProof,
              !receiptMatches,
              !isOwnCommit else {
            return false
        }
        if eventEpoch <= 0 {
            return true
        }
        return UInt64(eventEpoch) <= localEpoch
    }
}

/// Thread-safe admission and sequencing for missing-group bootstrap. A scope remains admitted
/// until its active bootstrap completes, so concurrent lifecycle callbacks cannot start a second
/// external join for the same channel.
final class E2eeBootstrapQueue {
    private struct Entry { let cid: ChannelId; let ticket: UUID }
    private let lock = NSLock()
    private var pending: [Entry] = [], urgent: [Entry] = []
    private var head = 0, urgentHead = 0, priorityStreak = 0
    private var admitted: [String: UUID] = [:]
    private var promoted = Set<UUID>()
    private var deferredSync = Set<String>()
    private var invitationSyncRequired = Set<String>()
    private var completedInvitationSyncScopes = Set<String>()
    private var localAccepts: [String: UUID] = [:]
    private var handledLocalAccepts: [String: UUID] = [:]
    private var active: Entry?
    private var foregroundInvitation: Entry?
    private var isRunning = false
    private var prepared: [Entry] = []
    private var preparedHead = 0
    private var preparedIds = Set<String>()
    private var pointReads = Set<String>()
    private var preparedPoints: [Entry] = []
    private var preparedPointHead = 0
    private var syncing = Set<String>()
    private var fullSyncRequested = false
    private var activePriorityCid: String?

    func enqueue(_ cid: ChannelId) -> Bool { enqueue([cid]) }

    func enqueue(_ cids: [ChannelId]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        for cid in cids where admitted[cid.rawValue] == nil {
            let entry = Entry(cid: cid, ticket: UUID())
            admitted[cid.rawValue] = entry.ticket; pending.append(entry)
        }
        return startIfNeeded()
    }

    /// Promote queued scope admission, never the active operation. Duplicate opens coalesce.
    func enqueuePriority(_ cid: ChannelId) -> Bool {
        lock.lock(); defer { lock.unlock() }
        activePriorityCid = cid.rawValue
        let added = pointReads.insert(cid.rawValue).inserted
        if preparedIds.contains(cid.rawValue) || syncing.contains(cid.rawValue) {
            if preparedIds.contains(cid.rawValue), let ticket = admitted[cid.rawValue],
               added || !preparedPoints[preparedPointHead...].contains(where: { $0.cid == cid && $0.ticket == ticket }) {
                preparedPoints.append(Entry(cid: cid, ticket: ticket))
            }
            return startIfNeeded()
        }
        if admitted[cid.rawValue] == nil {
            let entry = Entry(cid: cid, ticket: UUID())
            admitted[cid.rawValue] = entry.ticket; pending.append(entry)
        }
        if active?.cid != cid, foregroundInvitation?.cid != cid,
           let ticket = admitted[cid.rawValue], promoted.insert(ticket).inserted {
            urgent.append(Entry(cid: cid, ticket: ticket))
        }
        return startIfNeeded()
    }

    /// An accepted invitation can use one independent network turn while another scope
    /// owns startup preparation. A scope with an existing owner keeps its operation.
    func beginForegroundInvitation(_ cid: ChannelId) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let active, active.cid != cid, foregroundInvitation == nil,
              syncing.isEmpty, !preparedIds.contains(cid.rawValue) else { return false }
        let ticket = admitted[cid.rawValue] ?? UUID()
        admitted[cid.rawValue] = ticket
        promoted.remove(ticket)
        foregroundInvitation = Entry(cid: cid, ticket: ticket)
        return true
    }

    func ownsForegroundInvitation(_ cid: ChannelId) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return foregroundInvitation?.cid == cid
    }

    func isActiveBootstrap(_ cid: ChannelId) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return active?.cid == cid || foregroundInvitation?.cid == cid
    }

    private func startIfNeeded() -> Bool {
        guard !isRunning, head < pending.count || urgentHead < urgent.count || preparedHead < prepared.count else { return false }
        isRunning = true; return true
    }

    func dequeue() -> ChannelId? {
        lock.lock(); defer { lock.unlock() }
        guard active == nil, foregroundInvitation == nil, syncing.isEmpty else { return nil }
        // Every entry is skipped/dequeued once. Ticket identity fences old promoted slots
        // if the same scope is legitimately re-enqueued after an earlier completion.
        while head < pending.count {
            let entry = pending[head]
            if admitted[entry.cid.rawValue] == entry.ticket && !promoted.contains(entry.ticket) { break }
            head += 1
        }
        while urgentHead < urgent.count {
            let entry = urgent[urgentHead]
            if admitted[entry.cid.rawValue] == entry.ticket && promoted.contains(entry.ticket) { break }
            urgentHead += 1
        }
        let next: Entry
        if let activeCid = activePriorityCid,
           let idx = urgent[urgentHead...].firstIndex(where: {
               $0.cid.rawValue == activeCid && admitted[$0.cid.rawValue] == $0.ticket && promoted.contains($0.ticket)
           }) {
            next = urgent.remove(at: idx); promoted.remove(next.ticket); priorityStreak += 1
        } else if urgentHead < urgent.count && (priorityStreak < 2 || head == pending.count) {
            next = urgent[urgentHead]; urgentHead += 1; promoted.remove(next.ticket); priorityStreak += 1
        } else if head < pending.count {
            next = pending[head]; head += 1; priorityStreak = 0
        } else {
            pending.removeAll(keepingCapacity: true); urgent.removeAll(keepingCapacity: true)
            head = 0; urgentHead = 0; priorityStreak = 0; active = nil
            // A point read can consume a prepared entry without advancing preparedHead.
            isRunning = !preparedIds.isEmpty
            return nil
        }
        active = next; return next.cid
    }

    func finish(_ cid: ChannelId) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if active?.cid == cid { admitted.removeValue(forKey: cid.rawValue); active = nil }
        if foregroundInvitation?.cid == cid {
            admitted.removeValue(forKey: cid.rawValue)
            foregroundInvitation = nil
        }
        if activePriorityCid == cid.rawValue { activePriorityCid = nil }
        pointReads.remove(cid.rawValue)
        completedInvitationSyncScopes.remove(cid.rawValue)
        return deferredSync.remove(cid.rawValue) != nil
    }

    /// A completed join is not messaging Ready. Keep the scope admitted until batch catch-up.
    func prepareForBatchSync(_ cid: ChannelId) {
        lock.lock(); defer { lock.unlock() }
        guard let entry = active, entry.cid == cid else { return }
        active = nil
        if preparedIds.insert(cid.rawValue).inserted {
            prepared.append(entry)
            if pointReads.contains(cid.rawValue) { preparedPoints.append(entry) }
        }
    }

    /// The normal path drains joins first; an explicit open may request one point read.
    func takeSyncBatch(limit: Int = Int.max, pointOnly: Bool = false) -> [ChannelId] {
        lock.lock(); defer { lock.unlock() }
        guard active == nil, foregroundInvitation == nil, syncing.isEmpty else { return [] }
        var result: [ChannelId] = []
        if pointOnly {
            if let activeCid = activePriorityCid,
               let idx = preparedPoints[preparedPointHead...].firstIndex(where: {
                   $0.cid.rawValue == activeCid && admitted[$0.cid.rawValue] == $0.ticket &&
                       pointReads.contains($0.cid.rawValue) && preparedIds.contains($0.cid.rawValue)
               }) {
                let entry = preparedPoints.remove(at: idx)
                if preparedIds.remove(entry.cid.rawValue) != nil {
                    result = [entry.cid]; priorityStreak += 1
                }
            } else if priorityStreak < 2 {
                while preparedPointHead < preparedPoints.count {
                    let entry = preparedPoints[preparedPointHead]; preparedPointHead += 1
                    if admitted[entry.cid.rawValue] == entry.ticket && pointReads.contains(entry.cid.rawValue) &&
                        preparedIds.remove(entry.cid.rawValue) != nil {
                        result = [entry.cid]; priorityStreak += 1; break
                    }
                }
            } else {
                return []
            }
            if preparedPointHead == preparedPoints.count { preparedPoints.removeAll(keepingCapacity: true); preparedPointHead = 0 }
        } else {
            while preparedHead < prepared.count && result.count < limit {
                let entry = prepared[preparedHead]; preparedHead += 1
                if preparedIds.remove(entry.cid.rawValue) != nil { result.append(entry.cid) }
            }
            if preparedHead == prepared.count { prepared.removeAll(keepingCapacity: true); preparedHead = 0 }
        }
        syncing.formUnion(result.map(\.rawValue))
        for cid in result { deferredSync.remove(cid.rawValue) }
        return result
    }

    func finishSyncBatch(_ cids: [ChannelId], excludingDeferredSync excluded: Set<String> = []) {
        lock.lock(); defer { lock.unlock() }
        for cid in cids {
            syncing.remove(cid.rawValue); pointReads.remove(cid.rawValue)
            if activePriorityCid == cid.rawValue { activePriorityCid = nil }
            let hadDeferred = deferredSync.remove(cid.rawValue) != nil
            if hadDeferred, !excluded.contains(cid.rawValue), let ticket = admitted[cid.rawValue] {
                if preparedIds.insert(cid.rawValue).inserted { prepared.append(Entry(cid: cid, ticket: ticket)) }
            } else { admitted.removeValue(forKey: cid.rawValue) }
        }
    }

    func requeueForMissingGroupRecovery(_ cids: [ChannelId]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        for cid in cids {
            deferredSync.remove(cid.rawValue)
            invitationSyncRequired.remove(cid.rawValue)
            completedInvitationSyncScopes.insert(cid.rawValue)
            if admitted[cid.rawValue] == nil {
                let entry = Entry(cid: cid, ticket: UUID())
                admitted[cid.rawValue] = entry.ticket
                pending.append(entry)
            }
        }
        return startIfNeeded()
    }

    func takeCompletedInvitationSyncForRecovery(_ cid: ChannelId) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return completedInvitationSyncScopes.remove(cid.rawValue) != nil
    }

    func deferSyncIfAdmitted(_ cid: ChannelId) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard admitted[cid.rawValue] != nil else { return false }
        deferredSync.insert(cid.rawValue); return true
    }

    @discardableResult
    func markLocalAccept(_ cid: ChannelId) -> UUID {
        lock.lock(); defer { lock.unlock() }
        let token = UUID()
        localAccepts[cid.rawValue] = token
        return token
    }

    func clearLocalAccept(_ cid: ChannelId, token: UUID) {
        lock.lock(); defer { lock.unlock() }
        if localAccepts[cid.rawValue] == token {
            localAccepts.removeValue(forKey: cid.rawValue)
        }
    }

    func hasHandledLocalAccept(_ cid: ChannelId, token: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return handledLocalAccepts[cid.rawValue] == token
    }

    func requireInvitationSync(_ cid: ChannelId, locallyAccepted: Bool = false, localAcceptToken: UUID? = nil) {
        lock.lock(); defer { lock.unlock() }
        invitationSyncRequired.insert(cid.rawValue)
        if locallyAccepted {
            localAccepts[cid.rawValue] = localAcceptToken ?? localAccepts[cid.rawValue] ?? UUID()
        }
    }

    func takeLocalAccept(_ cid: ChannelId) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let token = localAccepts.removeValue(forKey: cid.rawValue) else { return false }
        handledLocalAccepts[cid.rawValue] = token
        return true
    }

    func needsInvitationSync(_ cid: ChannelId) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return invitationSyncRequired.contains(cid.rawValue)
    }

    func completeInvitationSync(_ cid: ChannelId) {
        lock.lock(); defer { lock.unlock() }
        invitationSyncRequired.remove(cid.rawValue)
    }

    func contains(_ cid: ChannelId) -> Bool {
        lock.lock(); defer { lock.unlock() }; return admitted[cid.rawValue] != nil
    }

    func deferFullSyncIfAdmitted(inventoryLoading: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard inventoryLoading || !admitted.isEmpty else { return false }
        fullSyncRequested = true
        return true
    }

    func hasPendingWorkOrFullSync(for cidRaw: String, inventoryLoading: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return inventoryLoading || fullSyncRequested || admitted[cidRaw] != nil
    }

    /// Called only after dequeue has drained join preparation, before claiming transport.
    func takeFullSyncRequest() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard active == nil, foregroundInvitation == nil, syncing.isEmpty, fullSyncRequested else { return false }
        fullSyncRequested = false
        return true
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        pending.removeAll(); urgent.removeAll(); head = 0; urgentHead = 0; priorityStreak = 0
        admitted.removeAll(); promoted.removeAll(); deferredSync.removeAll(); active = nil; isRunning = false
        invitationSyncRequired.removeAll(); completedInvitationSyncScopes.removeAll(); localAccepts.removeAll(); handledLocalAccepts.removeAll(); foregroundInvitation = nil
        prepared.removeAll(); preparedHead = 0; preparedIds.removeAll(); pointReads.removeAll(); syncing.removeAll()
        preparedPoints.removeAll(); preparedPointHead = 0
        fullSyncRequested = false
        activePriorityCid = nil
    }
}

enum E2eePartialWelcomeFallbackEligibility: Equatable {
    case missingTypedPrerequisite
    case disabled
    case eligible

    static func resolve(hasTypedPrerequisite: Bool, controlEnabled: Bool) -> Self {
        guard hasTypedPrerequisite else { return .missingTypedPrerequisite }
        return controlEnabled ? .eligible : .disabled
    }
}

/// A value snapshot, not a second scheduler. Nested non-gated topics inherit membership;
/// isolated topics need the independently authorized, fully paged topic query.
enum E2eeSessionInventory {
    static func channels(roots: [ChannelPayload], topics: [ChannelPayload], userId: String, includingStandard: Bool = false) -> [String: String] {
        func eligible(_ row: ChannelPayload) -> Bool {
            guard row.channel.deletedAt == nil, row.channel.isClosedTopic != true,
                  let membership = row.membership, membership.userId == userId,
                  membership.isBanned != true, membership.isBlocked != true,
                  let role = membership.role else { return false }
            return [.owner, .admin, .moderator, .member].contains(role)
        }
        func scope(_ row: ChannelPayload) -> String {
            (row.channel.e2eeGroupId ?? (row.channel.gate == true ? row.channel.cid : row.channel.parentcid ?? row.channel.cid)).rawValue
        }
        var result: [String: String] = [:]
        for root in roots where eligible(root) {
            if includingStandard || root.channel.mlsEnabled { result[root.channel.cid.rawValue] = scope(root) }
            for topic in root.topics ?? [] where topic.channel.deletedAt == nil && topic.channel.isClosedTopic != true {
                // The full root payload contains all nested topics, but a parent's role
                // cannot grant admission to a topic with its own MLS scope.
                guard (includingStandard || root.channel.mlsEnabled), scope(topic) == scope(root) else { continue }
                if topic.membership != nil && !eligible(topic) { continue }
                result[topic.channel.cid.rawValue] = scope(topic)
            }
        }
        for topic in topics where eligible(topic) && (includingStandard || topic.channel.mlsEnabled) {
            result[topic.channel.cid.rawValue] = scope(topic)
        }
        return result
    }
}

enum E2eeApplicationEpochAction: Equatable {
    case preJoinHistorical
    case pendingGroup
    case decrypt

    static func resolve(
        envelope: E2eSyncEventEnvelope,
        messageEpoch: Int64?,
        firstDecryptableEpoch: Int64?,
        joinBoundary: E2eSyncEventEnvelope?,
        awaitingExternalCommitBoundary: Bool,
        hasGroup: Bool
    ) -> Self {
        if let joinBoundary,
           E2eSyncEventEnvelope.canonicalScopeSyncOrder(envelope, joinBoundary) {
            return .preJoinHistorical
        }
        if let messageEpoch, let firstDecryptableEpoch,
           messageEpoch < firstDecryptableEpoch {
            return .preJoinHistorical
        }
        // A merged external-join receipt makes the local group crypto-safe, but it does not
        // identify which same-epoch application events are before the external commit yet.
        // Keep them durable until that exact boundary is applied.
        if awaitingExternalCommitBoundary { return .pendingGroup }
        return hasGroup ? .decrypt : .pendingGroup
    }

    // Kept for focused classifier tests and callers that do not have a durable envelope yet.
    static func resolve(
        messageEpoch: Int64?,
        firstDecryptableEpoch: Int64?,
        hasGroup: Bool
    ) -> Self {
        if let messageEpoch, let firstDecryptableEpoch, messageEpoch < firstDecryptableEpoch {
            return .preJoinHistorical
        }
        return hasGroup ? .decrypt : .pendingGroup
    }
}

/// Classifies the only safe application-message replay shortcut after a process interruption.
///
/// OpenMLS may report `MessageAlreadyConsumed` when the receiver ratchet was saved before the
/// durable apply cursor advanced, OR `TooDistantInThePast` / `NoPastEpochData` if OS `SIGKILL`
/// landed right across an epoch rotation or ratchet advance after `MessageDecryptDTO` had already
/// been committed. The event can be finalized from the local plaintext cache ONLY when that cache
/// proves it came from the exact same SHA-256 ciphertext hash. Every other error (including AEAD
/// tamper/bad tag/wrong epoch/malformed TLS message) and any missing/mismatched proof MUST NOT
/// use the shortcut.
enum E2eeApplicationReplayRecovery {
    static func canFinalizeFromCachedPlaintext(
        error: Error,
        cachedCiphertextHash: Data?,
        ciphertext: Data
    ) -> Bool {
        guard let mlsError = error as? MlsError,
              let cachedCiphertextHash else {
            return false
        }
        switch mlsError {
        case .MessageAlreadyConsumed,
             .CannotDecryptOwnMessage,
             .TooDistantInThePast,
             .NoPastEpochData:
            return cachedCiphertextHash == Data(SHA256.hash(data: ciphertext))
        default:
            return false
        }
    }
}

private enum E2eeSyncApplyDisposition {
    /// The event body is complete, but the caller must atomically advance its durable apply cursor.
    case requiresCursorAdvance
    case awaitingWelcomeAdmission
    case obsoleteWelcome
    /// A verified pre-join edit is retained as encrypted history, without replaying it.
    case preJoinEncryptedUpdate(generation: Int)
    /// The event and exact apply cursor were already finalized in one durable-store transaction.
    case cursorAdvancedAtomically
    /// The external commit is already in the local provider. Persist cursor, boundary and receipt
    /// finalization together instead of reopening the old cursor/receipt crash window.
    case finalizeExternalJoin(
        commitHash: Data,
        epoch: UInt64,
        deviceId: String,
        requireReceipt: Bool
    )
    /// Application classification and cursor movement must be committed together.
    case application(E2eeApplicationDisposition)
}

/// Observable lifecycle state for one channel's effective MLS group.
public enum E2eeChannelReadiness: String, Equatable, Sendable {
    /// Posted with the owning client's sessionSyncProgress as the object.
    public static let changed = Notification.Name("io.ermis.e2ee.channel.readiness")

    case restoring
    case syncing
    case joining
    case waitingForRepair = "waiting_for_repair"
    case manualInterventionRequired = "manual_intervention_required"
    case rebootstrapping
    case recovered
    case historyIncomplete = "history_incomplete"
    case clientUpgradeRequired = "client_upgrade_required"
    case infrastructureRetryable = "infrastructure_retryable"
    case degradedNeedsUserRetry = "degraded_needs_user_retry"
    case ready
    case needsRetry
    case failed
}

enum E2eeMlsRebootstrapFailureClassifier {
    static func isMlsDeviceUnauthorized(_ error: Error) -> Bool {
        KeyPackageIdempotency.isMlsDeviceUnauthorized(error)
    }

    static func readiness(for error: Error) -> E2eeChannelReadiness {
        if isMlsDeviceUnauthorized(error) {
            return .manualInterventionRequired
        }
        if error is ExternalJoinResyncBudgetExhaustedError {
            return .degradedNeedsUserRetry
        }
        if let cooldown = error as? ExternalJoinResyncCooldownError {
            return cooldown.isDegradedNeedsUserRetry ? .degradedNeedsUserRetry : .infrastructureRetryable
        }
        let apiError: ErmisApiError?
        if let direct = error as? ErmisApiError {
            apiError = direct
        } else if let clientError = error as? ClientError {
            apiError = clientError.underlyingError as? ErmisApiError
        } else {
            apiError = nil
        }
        guard let apiError else { return .infrastructureRetryable }
        if [404, 405, 501].contains(apiError.httpStatusCode) {
            return .clientUpgradeRequired
        }
        switch apiError.mlsRebootstrapState {
        case .upgradeRequired?, .incompatibleServerClient?:
            return .clientUpgradeRequired
        case .repairing?, .eligible?, .cancelledRepairWon?:
            return .waitingForRepair
        case .preparing?:
            return .rebootstrapping
        default:
            return .infrastructureRetryable
        }
    }
}

/// Validates the server-owned KeyPackage refill contract shared by native clients.
/// Bellboy bounds the configured target to 100, and only a durable demand generation
/// authorizes client-side generation of new private KeyPackage material.
enum E2eeKeyPackageRefillPolicy {
    static let maximumTarget = 100
    static let maximumAttempts = 5
    static let retryBaseDelay: TimeInterval = 0.25
    static let cooldown: TimeInterval = 60
    static let minimumNextCheckInterval: TimeInterval = 60
    static let maximumNextCheckInterval: TimeInterval = 3600

    static func batchSize(
        remaining: Int,
        target: Int,
        lowWatermark: Int,
        requestedDelta: Int,
        refillGeneration: Int?,
        recommendedAction: String? = nil,
        signerRecoveryRequired: Bool = false
    ) -> Int? {
        guard remaining >= 0,
              (1...maximumTarget).contains(target),
              lowWatermark >= 0,
              lowWatermark < target,
              requestedDelta == max(target - remaining, 0)
        else {
            return nil
        }
        if let refillGeneration, refillGeneration > 0 {
            guard requestedDelta > 0,
                  requestedDelta <= target
            else {
                return requestedDelta == 0 ? 0 : nil
            }
            return requestedDelta
        }
        // B05 #16: Honor server-advised proactive refill (`recommended_action == "refill"`)
        // when expiring KPs warrant replenishment even before a durable refill_generation opens.
        if recommendedAction == "refill" {
            guard requestedDelta > 0,
                  requestedDelta <= target
            else {
                return requestedDelta == 0 ? 0 : nil
            }
            return requestedDelta
        }
        if signerRecoveryRequired || recommendedAction == "rotate_and_refill" {
            return requestedDelta <= target ? requestedDelta : nil
        }
        return requestedDelta == 0 || remaining > lowWatermark ? 0 : nil
    }

    static func batchSize(for count: KeyPackagesCountPayload) -> Int? {
        if let usableCount = count.usableCount, usableCount != count.remaining {
            return nil
        }
        if let expiringCount = count.expiringCount, expiringCount < 0 {
            return nil
        }
        if let expiryUnknownCount = count.expiryUnknownCount, expiryUnknownCount < 0 {
            return nil
        }
        return batchSize(
            remaining: count.effectiveUsableCount,
            target: count.target,
            lowWatermark: count.lowWatermark,
            requestedDelta: count.requestedDelta,
            refillGeneration: count.refillGeneration,
            recommendedAction: count.recommendedAction,
            signerRecoveryRequired: count.signerRecoveryRequired == true
        )
    }

    /// Bounds server-advised `next_check_after_seconds` to `[60s, 3600s]`.
    /// Returns `nil` for absent or non-positive values so legacy servers retain default behavior.
    static func boundedNextCheckInterval(_ seconds: Int?) -> TimeInterval? {
        guard let seconds, seconds > 0 else { return nil }
        return min(maximumNextCheckInterval, max(minimumNextCheckInterval, TimeInterval(seconds)))
    }

    static func shouldReconcileHealthCheck(
        remaining: Int,
        target: Int,
        lowWatermark: Int
    ) -> Bool {
        remaining >= 0
            && (1...maximumTarget).contains(target)
            && lowWatermark >= 0
            && lowWatermark < target
            && remaining <= lowWatermark
    }

    static func isValidEvent(
        usableCount: Int,
        target: Int,
        requestedDelta: Int,
        generation: Int
    ) -> Bool {
        usableCount >= 0
            && (1...maximumTarget).contains(target)
            && usableCount <= target
            && requestedDelta == target - usableCount
            && requestedDelta > 0
            && generation > 0
    }
}

class E2eRepository: EventsControllerDelegate {
    let database: DatabaseContainer
    let eventNotificationCenter: EventNotificationCenter
    var archiveRecovery: E2eeArchiveRecovery?
    private let historyPageLock = NSLock()
    private var historyPageSession = UUID()
    private var channelListPreviews: [String: (ChannelId, MessagePayload)] = [:]
    private var lastRequestedHistoryPage: (ChannelId, [E2eeArchiveWire], Bool)?
    // True = active, false = settled for this session; fingerprints only.
    private var historyPagesInFlight: [String: Bool] = [:]
    let sessionProgress = SessionSyncProgress()
    var syncStartupTelemetry: SyncStartupTelemetry?
    /// Feature flag controlling whether sync traffic routes through `UnifiedSyncScheduler` (`B07`).
    /// Set to `false` to roll back cleanly to the pre-B07 legacy coordinator path.
    var unifiedSyncSchedulerEnabled: Bool = true
    var unifiedSyncScheduler: UnifiedSyncScheduler
    /// Multi-dimensional Batch External Join configuration (`B08`, DEC084).
    var batchExternalJoinConfig: BatchExternalJoinConfig = .automatic()
    private var syncProgressTicket: SessionSyncProgress.Ticket?
    private var syncIncludesStandard = false
    private var standardSyncFinishing = false
    let mlsClient: MlsClient
    let apiClient: APIClient
    let keyPackageIdempotency = KeyPackageConsumeIdempotencyCoordinator()
    /// Per-channel External Commit Resync cooldown, retry budget (`maxResyncAttempts = 3`),
    /// and privacy-safe structured telemetry coordinator (`B09`).
    let resyncCoordinator = MlsExternalCommitResyncCoordinator()
    lazy var mlsBootstrapCoordinator = MlsBootstrapOperationCoordinator(
        defaults: mlsClient.userDefaults
    )
    private lazy var terminalDeviceUnauthorizedStore = E2eeMlsTerminalDeviceUnauthorizedStore(
        defaults: mlsClient.userDefaults
    )
    var mlsRolloutControls = E2eeMlsRolloutControls() {
        didSet {
            parallelSyncScheduler.maxDecryptWorkers = mlsRolloutControls.maxDecryptWorkers
        }
    }

    /// Runtime kill-switch & worker pool size (`1...4`) for Wave 2 parallel offline decryption.
    /// Setting to `1` immediately falls back to strict single-worker serial execution.
    var maxDecryptWorkers: Int {
        get { parallelSyncScheduler.maxDecryptWorkers }
        set {
            mlsRolloutControls.maxDecryptWorkers = newValue
            parallelSyncScheduler.maxDecryptWorkers = newValue
        }
    }

    /// Wave 2 bounded `K = 1...4` parallel Stage A decrypt pool + shared per-scope lease
    /// coordinator + Stage B single serial committer micro-batcher.
    lazy var parallelSyncScheduler: MlsParallelSyncScheduler = {
        MlsParallelSyncScheduler(
            maxDecryptWorkers: mlsRolloutControls.maxDecryptWorkers,
            serialCommitDispatcher: { [weak self] priority, work, onCancel in
                guard let self else {
                    onCancel()
                    return
                }
                self.mutationExecutor.enqueuePreLeased(
                    priority: priority,
                    work: work,
                    onCancel: onCancel
                )
            },
            stageBCommitHandler: { [weak self] batch in
                self?.commitParallelStageBBatch(batch)
            }
        )
    }()

    private lazy var e2eeAttachmentReceiveCoordinator = E2eeAttachmentReceiveCoordinator(
        apiClient: apiClient,
        database: database
    )
    private var previewRequestHandlerId: UUID?

    private lazy var groupInfoRepairCoordinator = GroupInfoRepairCoordinator(
        store: UserDefaultsGroupInfoRepairStore(defaults: mlsClient.userDefaults)
    ) { cid, status, retryDelay in
        var userInfo: [String: Any] = ["cid": cid, "status": status.rawValue]
        if let retryDelay { userInfo["retry_after_seconds"] = retryDelay }
        NotificationCenter.default.post(
            name: .ermisGroupInfoRepairStateChanged,
            object: nil,
            userInfo: userInfo
        )
    }
    
    let eventController: EventsController
    
    private let keyPackageRefillStateQueue = DispatchQueue(
        label: "io.ermis.e2e.key-package-refill-state"
    )
    private var keyPackageRefillSchedule = MlsKeyPackageRefillSchedule()
    private var keyPackageRefillToken: UUID?
    private var keyPackagePipeline: MlsKeyPackagePipeline?
    private var keyPackageWake: DispatchWorkItem?
    private var welcomeBoundaryWakes = Set<String>() // protected by durableApplyLock
    
    private static let loginTimeKey = "ermis_mls_login_time"
    
    /// The timestamp when the current user session started on this device.
    /// Stored in UserDefaults so it survives app restarts but is device-local.
    var loginTime: Date? {
        get { mlsClient.userDefaults.object(forKey: Self.loginTimeKey) as? Date }
        set { mlsClient.userDefaults.set(newValue, forKey: Self.loginTimeKey) }
    }
    
    /// Returns the saved composite sync cursor (`{created_at, event_id}`) for a channel/scope,
    /// or nil if none is stored. Scoped by the current userId so cursors from different users
    /// don't interfere. A legacy millisecond cursor (from before the scope_sync migration) is
    /// transparently upgraded to a composite cursor with the all-zero event id.
    private func e2eSyncCursor(for channelId: String) -> ScopeSyncCursorPayload? {
        guard let userId = mlsClient.userId else { return nil }
        guard let userCursors = mlsClient.userDefaults.dictionary(forKey: MlsClient.cursorKey)?[userId] as? [String: Any],
              let raw = userCursors[channelId] else { return nil }
        if let dict = raw as? [String: String],
           let createdAt = dict["created_at"], let eventId = dict["event_id"] {
            return ScopeSyncCursorPayload(createdAt: createdAt, eventId: eventId)
        }
        // Backward-compat: migrate a legacy millisecond cursor to a composite cursor.
        if let ms = (raw as? NSNumber)?.int64Value {
            return Self.cursor(fromMilliseconds: ms)
        }
        return nil
    }

    /// Saves composite sync cursors for the given channels/scopes into UserDefaults.
    /// Scoped by the current userId so cursors from different users don't interfere.
    private func saveE2eSyncCursorsToUserDefaults(_ cursors: [String: ScopeSyncCursorPayload]) {
        guard let userId = mlsClient.userId else { return }
        var all = mlsClient.userDefaults.dictionary(forKey: MlsClient.cursorKey) ?? [:]
        var userCursors = all[userId] as? [String: Any] ?? [:]
        for (cid, cursor) in cursors {
            userCursors[cid] = ["created_at": cursor.createdAt, "event_id": cursor.eventId]
        }
        all[userId] = userCursors
        mlsClient.userDefaults.set(all, forKey: MlsClient.cursorKey)
    }

    /// Removes the sync cursor for a given channel ID from UserDefaults.
    /// Called when an MLS group is deleted so the stale cursor doesn't persist.
    private func removeE2eSyncCursor(for channelId: String) {
        guard let userId = mlsClient.userId else { return }
        var all = mlsClient.userDefaults.dictionary(forKey: MlsClient.cursorKey) ?? [:]
        var userCursors = all[userId] as? [String: Any] ?? [:]
        userCursors.removeValue(forKey: channelId)
        all[userId] = userCursors
        mlsClient.userDefaults.set(all, forKey: MlsClient.cursorKey)
    }

    /// Advances the sync cursor for a channel to "now" (with the all-zero event id).
    ///
    /// Called when the local MLS group is deleted because of a removal / self-leave.
    /// Per the E2EE sync contract, a removed/self-left device must ADVANCE the cursor —
    /// NOT clear it. If the cursor is cleared, a later re-add/re-invite has no saved
    /// cursor, so `resolveSyncCursor` falls back to `memberCreatedAt`/`mlsGroupJoinedAt`,
    /// which the server keeps at the ORIGINAL membership time. The sync then replays the
    /// original Welcome, whose KeyPackage was already consumed, and `joinWithWelcome`
    /// fails with `NoMatchingKeyPackage` — leaving the re-joined user unable to decrypt.
    /// Pinning the cursor to the leave time makes the next sync fetch only the NEW Welcome.
    private func advanceE2eSyncCursor(for channelId: String) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        saveE2eSyncCursorsToUserDefaults([channelId: Self.cursor(fromMilliseconds: nowMs)])
    }

    /// The all-zero event id used as the tie-breaker for cursors that have no server event id
    /// (boundary cursors derived from membership/join time, or cursors advanced to "now").
    private static let zeroEventId = "00000000-0000-0000-0000-000000000000"

    /// Builds a composite cursor from a millisecond timestamp, using the all-zero event id.
    private static func cursor(fromMilliseconds ms: Int64) -> ScopeSyncCursorPayload {
        ScopeSyncCursorPayload(createdAt: rfc3339String(fromMilliseconds: ms), eventId: zeroEventId)
    }

    /// Converts milliseconds since epoch to an RFC3339 string with millisecond precision
    /// (e.g. "2026-05-17T10:00:00.755Z"). Millisecond is the true resolution of the `Int64`
    /// input, and this exact `.SSS` shape round-trips through `parseRemovedAt`, which the
    /// kick/re-add detection in `resolveSyncCursor` relies on.
    private static func rfc3339String(fromMilliseconds ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: date)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
            components.year!, components.month!, components.day!,
            components.hour!, components.minute!, components.second!,
            Int(ms % 1000)
        )
    }

    /// UserDefaults key for the user-scoped `removed_channels` sync cursor.
    private static let removedCursorKey = "ermis_e2e_removed_cursor"

    /// Loads the saved `removed_channels` cursor for the current user, or nil on first sync.
    /// Scoped by userId so cursors from different users don't interfere.
    private func loadRemovedSyncCursor() -> RemovedSyncCursorPayload? {
        guard let userId = mlsClient.userId else { return nil }
        do {
            if let durableCursor = try durableInboxStore.removedCursor(accountId: userId) {
                return durableCursor
            }
        } catch {
            log.error(
                "[E2eSync] state=removed_cursor_read_failed \(PrivacySafeLogMetadata.errorFields(error))",
                subsystems: .mls
            )
            return nil
        }

        // Migration-only fallback. Once the Core Data cursor exists it is authoritative.
        let all = mlsClient.userDefaults.dictionary(forKey: Self.removedCursorKey) as? [String: [String: String]]
        guard let dict = all?[userId],
              let removedAt = dict["removed_at"],
              let eventId = dict["event_id"] else { return nil }
        return RemovedSyncCursorPayload(removedAt: removedAt, eventId: eventId)
    }

    /// Persists the `removed_channels` cursor for the current user. Stored as RFC3339
    /// strings so sub-millisecond precision in `removed_at` is preserved.
    private func saveRemovedSyncCursor(_ cursor: RemovedSyncCursorPayload) {
        guard let userId = mlsClient.userId else { return }
        var all = mlsClient.userDefaults.dictionary(forKey: Self.removedCursorKey) as? [String: [String: String]] ?? [:]
        all[userId] = ["removed_at": cursor.removedAt, "event_id": cursor.eventId]
        mlsClient.userDefaults.set(all, forKey: Self.removedCursorKey)
    }

    private enum RemovedChannelDisposition {
        case removeChannel, retireOldGroup, keep
    }

    private func removedChannelDisposition(cid: ChannelId, removedAt: Date,
                                           removalType: String?) -> RemovedChannelDisposition {
        guard removalType != "channel_deleted" else { return .removeChannel }

        var joinedAt: Date?
        var newerMembership = false
        e2eReadContext.performAndWait {
            let channel = ChannelDTO.load(cid: cid, context: e2eReadContext)
            joinedAt = channel?.mlsGroupJoinedAt?.bridgeDate
            if let member = channel?.membership, member.user.userId == mlsClient.userId {
                newerMembership = Self.hasNewerActiveMembership(
                    memberCreatedAt: member.memberCreatedAt?.bridgeDate,
                    isJoined: member.isJoined || member.channelRoleRaw == MemberRole.pending.rawValue,
                    removedAt: removedAt
                )
            }
        }
        if let joinedAt, joinedAt > removedAt { return .keep }
        // A new invitation protects its metadata and pending Welcome. A known older
        // cryptographic join must still be retired before the Welcome is applied.
        if newerMembership { return joinedAt == nil ? .keep : .retireOldGroup }
        return .removeChannel
    }

    /// Parses an RFC3339 `removed_at` string (with or without fractional seconds) to a `Date`.
    private static func parseRemovedAt(_ string: String) -> Date? {
        if let date = DateFormatter.Ermis.rfc3339Date(from: string) { return date }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: string) { return date }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: string)
    }

    /// Tracks minimum target epochs required by advanced-epoch bootstrap catch-up (`B02-IOS-10`)
    /// so readiness NEVER publishes `.ready` before catch-up sync applies intervening commits.
    /// Guarded by `readinessLock`.
    private var bootstrapCatchupTargetEpochs: [String: UInt64] = [:]

    /// Test-only fault-injection seams for `B02-IOS-06` (interruption right after native save and
    /// real merge/save failure). Always `nil` in production.
    var onAfterBootstrapPrepareBeforeStagedPersist: ((ChannelId) throws -> Void)?
    var onBeforeBootstrapMergeSave: ((ChannelId) throws -> Void)?

    /// Serializes every OpenMLS group mutation in the main app process. This includes decrypt,
    /// sync protocol events, outgoing encryption, membership commits, external join and deletion.
    private let mutationExecutor = MlsMutationExecutor()
    
    /// Guards against multiple concurrent syncPage tasks.
    /// Only one sync (from either `performE2eSync` or `performE2eChannelSync`) can run at a time.
    private let syncLock = NSLock()
    private var isSyncing = false
    private var activeSyncCids: Set<String> = []
    // HTTP/job completion is not proof of a successful live catch-up. Protected by syncLock.
    private var unverifiedLiveSyncScopes: Set<String> = []
    private struct LiveSyncCoverage {
        let completedAt: TimeInterval
        let demand: UUID
        let marker: MlsClient.GroupGenerationMarker?
        let membershipDate: Date?
    }
    private struct ScopeSyncDemand {
        let id: UUID
        let protocolDigest: String?
    }
    // Causal indexes for HTTP coalescing only; never runtime messaging permission.
    // All three maps are protected by syncLock and retired with the session.
    private var liveSyncCoverage: [String: LiveSyncCoverage] = [:]
    private var scopeSyncDemand: [String: ScopeSyncDemand] = [:]
    private var successfulSyncDemand: [String: UUID] = [:]
    private var successfulSyncConnectionEpochs: [String: UInt64] = [:]
    private var activeSyncMembershipDates: [String: Date] = [:]
    private var successfulSyncScopes: Set<String> = []
    private var publishedCompletedSyncScopes: Set<String> = []
    private var pendingSyncReadinessScopes: Set<String> = []
    private var deferredSyncCursors: [String: ScopeSyncCursorPayload] = [:]
    private var activeSyncCompletions: [() -> Void] = []
    private var pendingFullSyncAfterCurrent = false
    private var fullSyncQueuedOnThrottle = false
    // CP05_5 sync/startup telemetry metadata (guarded by `syncLock`).
    private var activeSyncTrigger: SyncTelemetryTrigger = .coldLogin
    private var activeSyncCoalescedCount = 0
    private var activeSyncEnqueuedAtMs: Double?
    private var pendingFullSyncTrigger: SyncTelemetryTrigger?
    private var pendingFullSyncCoalescedCount = 0
    private var pendingChannelSyncTrigger: SyncTelemetryTrigger?
    private var pendingChannelSyncCoalescedCount = 0
    private var throttleCoalescedCount = 0
    private var throttleQueuedAtMs: Double?
    private var recentlyExternalJoinedScopes: Set<String> = []
    /// `#12-audit`: Scopes whose background post-External-Join sync was deferred (or failed /
    /// interrupted by WS disconnect / detected metadata drift) and MUST run catch-up sync before
    /// being considered fully caught up. Cleared ONLY upon durable `e2ee_scope_sync` success.
    /// Guarded by `syncLock`.
    private var needsCatchupScopes: Set<String> = []
    /// `#12-audit` Scenario 2: Tracks live WebSocket connectivity and a monotonic disconnect counter
    /// so any disconnect during a bulk background join forbids skipping post-join sync.
    /// Guarded by `syncLock`.
    private var wsConnectedDuringCurrentSession: Bool = false
    private var wsDisconnectGeneration: UInt64 = 0
    private var inFlightBulkJoinScopes: Set<String> = []
    /// `#12-audit` Scenario 4: Bounded safe rewind cursor overrides for scopes with detected
    /// `mls_epoch` / `last_message_at` outbox lag (`> 2s`). Cleared on durable sync success.
    /// Guarded by `syncLock`.
    private var postJoinRewindCursors: [String: ScopeSyncCursorPayload] = [:]
    /// `#12-audit`: Latest validated server `acceptance_cursor` observed per scope during B06
    /// External Join acceptance. Guarded by `syncLock`.
    private var externalJoinAcceptanceCursors: [String: ExternalJoinAcceptanceCursorPayload] = [:]
    /// Monotonic connection lifecycle epoch incremented on every `ConnectionStatusUpdated`
    /// transition. While `> 0`, live WS decryption for a scope is gated until a `scope_sync`
    /// started in the current connection epoch completes for that scope. Guarded by `syncLock`.
    private var connectionSyncEpoch: UInt64 = 0
    /// Highest `connectionSyncEpoch` for which each scope has completed durable `scope_sync`.
    /// Guarded by `syncLock`.
    private var postConnectSyncedEpochByScope: [String: UInt64] = [:]
    private let retainedReplayLock = NSLock()
    private var retainedReplayBlockedCids: Set<String> = []
    private var pendingInitialSyncCursorBatches: [[String: ScopeSyncCursorPayload]] = []

    /// Maximum scopes per `POST /v1/e2ee/scope_sync` chunk in Wave 1 pipelined sync.
    static let scopeSyncChunkSize = 20

    /// Deterministically chunks multi-channel `scope_sync` cursors into `15-20` scope batches.
    /// Always keeps `priorityCid` alone in chunk 0 when multiple scopes are queued.
    static func chunkScopeSyncCursors(
        _ cursors: [String: ScopeSyncCursorPayload],
        priorityCid: String?,
        chunkSize: Int = scopeSyncChunkSize
    ) -> [[String: ScopeSyncCursorPayload]] {
        guard !cursors.isEmpty else { return [] }
        let boundedSize = max(1, chunkSize)
        var chunks: [[String: ScopeSyncCursorPayload]] = []
        let remainingKeys: [String]
        if cursors.count > 1, let priorityCid, let priorityCursor = cursors[priorityCid] {
            chunks.append([priorityCid: priorityCursor])
            remainingKeys = cursors.keys.filter { $0 != priorityCid }.sorted()
        } else {
            remainingKeys = cursors.keys.sorted()
        }
        var offset = 0
        while offset < remainingKeys.count {
            let end = min(offset + boundedSize, remainingKeys.count)
            var chunk: [String: ScopeSyncCursorPayload] = [:]
            chunk.reserveCapacity(end - offset)
            for key in remainingKeys[offset..<end] {
                if let cursor = cursors[key] {
                    chunk[key] = cursor
                }
            }
            if !chunk.isEmpty {
                chunks.append(chunk)
            }
            offset = end
        }
        return chunks
    }

    /// Holds at most one speculatively prefetched `scope_sync` chunk so at most 2 chunks
    /// are in-flight concurrently (1 active + 1 prefetched). Guarded by `syncLock`.
    private final class PrefetchedSyncChunk {
        let owner: UUID
        let cursors: [String: ScopeSyncCursorPayload]
        let requestedDemands: [String: UUID]
        let requestedConnectionEpoch: UInt64
        let telemetryContext: SyncTelemetryRequestContext?
        let scopeSyncSpan: StartupPhaseToken?
        var result: Result<E2eSyncPayload, Error>?
        var waitingConsumer: ((Result<E2eSyncPayload, Error>) -> Void)?

        init(
            owner: UUID,
            cursors: [String: ScopeSyncCursorPayload],
            requestedDemands: [String: UUID],
            requestedConnectionEpoch: UInt64,
            telemetryContext: SyncTelemetryRequestContext? = nil,
            scopeSyncSpan: StartupPhaseToken? = nil
        ) {
            self.owner = owner
            self.cursors = cursors
            self.requestedDemands = requestedDemands
            self.requestedConnectionEpoch = requestedConnectionEpoch
            self.telemetryContext = telemetryContext
            self.scopeSyncSpan = scopeSyncSpan
        }
    }
    private var prefetchedSyncChunk: PrefetchedSyncChunk?

    /// Per-channel sync requests that arrived while another sync was already running. Instead of
    /// dropping them (which left a freshly accepted/received channel un-synced until the next
    /// channel-list save), they are drained in `finishSync` as soon as the current sync ends.
    /// Guarded by `syncLock`.
    private var pendingChannelSyncCids: Set<String> = []
    private var pendingSyncCompletions: [() -> Void] = []
    /// Highest contiguous canonical `msg_seq` observed per channel/topic CID (`cid.rawValue`).
    /// Guarded by `syncLock`.
    private var realtimeContiguousMsgSeqByCid: [String: UInt64] = [:]
    /// Channel/topic CIDs observed under each MLS group scope so scope sync completion can reset
    /// their `msg_seq` anchors cleanly. Guarded by `syncLock`.
    private var realtimeObservedCidsByScope: [String: Set<String>] = [:]
    /// MLS group scopes whose realtime WebSocket decryption was deferred while a scope sync,
    /// durable inbox drain, or `msg_seq` gap catch-up was active. Guarded by `syncLock`.
    private var deferredRealtimeScopes: Set<String> = []
    /// MLS group scopes waiting for a successful `scope_sync` to reconcile a detected realtime
    /// `msg_seq` gap or missing-row race before resuming direct WS decryption. Guarded by `syncLock`.
    private var realtimeGapScopes: Set<String> = []
    /// Bounded retry counter for `realtimeGapScopes` when a gap-recovery `scope_sync` fails
    /// transiently (e.g. HTTP 503 or socket reconnect) so live decryption recovers in-session
    /// without requiring a cold app restart. Guarded by `syncLock`.
    private var realtimeGapRetryAttempts: [String: Int] = [:]
    /// Canonical `msg_seq` remembered for deferred WS messages so post-sync `reDecryptPendingMessages`
    /// can advance the contiguous anchor after decrypting without re-triggering gap detection.
    /// Guarded by `syncLock`.
    private var deferredRealtimeMsgSeqByMessageId: [String: UInt64] = [:]
    private struct HeldRealtimeApplication {
        let messageId: MessageId
        let encryptedData: Data
        let cid: ChannelId
        let seq: UInt64
    }
    /// Layer 1 Defense: Contiguous `msg_seq` Gap Gate + 250ms Reorder Hold + `scope_sync` Escalation.
    private lazy var realtimeGapGate: E2eeRealtimeGapGate<HeldRealtimeApplication> = E2eeRealtimeGapGate(
        onGapEscalated: { [weak self] scopeCid, _, reason in
            guard let self else { return }
            self.markRealtimeScopeDeferred(scopeCid, gap: true)
            log.info(
                "mls_telemetry event=realtime_gap_sync_started scope=\(scopeCid) reason=\(reason)",
                subsystems: .mls
            )
            if let scope = try? ChannelId(cid: scopeCid) {
                self.performE2eChannelSync(cid: scope, telemetryTrigger: .channelGap)
            }
        }
    )
    /// Layer 4 Defense: Bounded same-epoch `TooDistantInThePast` LKG self-rescue tracker
    /// (at most 1 automatic LKG rollback per `(scopeCid, epoch)`). Guarded by `syncLock`.
    private var sameEpochLkgRescuedEpochByScope: [String: Int64] = [:]
    private let membershipRequestLock = NSLock()
    private var membershipRequestsInFlight: Set<String> = []
    private var membershipPreparationInFlight: Set<String> = []
    private var membershipLastAttempt: [String: Date] = [:]

    func tryBeginMembershipPreparation(cid: ChannelId) -> Bool {
        membershipRequestLock.lock()
        defer { membershipRequestLock.unlock() }
        guard !membershipRequestsInFlight.contains(cid.rawValue) else { return false }
        return membershipPreparationInFlight.insert(cid.rawValue).inserted
    }

    func endMembershipPreparation(cid: ChannelId) {
        membershipRequestLock.lock()
        membershipPreparationInFlight.remove(cid.rawValue)
        membershipRequestLock.unlock()
    }
    var membershipMutationSender: ((MlsMembershipMutation, @escaping (Error?) -> Void) -> Void)?
    var membershipMutationStageHook: (String) throws -> Void = { _ in }

    /// Throttle for the full multi-channel sync. A connection transition is the normal trigger;
    /// the throttle still coalesces duplicate lifecycle/connect notifications defensively.
    private let syncThrottleInterval: TimeInterval = 2.0
    private let syncThrottleQueue = DispatchQueue(label: "io.ermis.e2e.sync-throttle")
    private var lastSyncTriggeredAt: Date?
    private var pendingSyncWorkItem: DispatchWorkItem?
    private var autoHealWorkItem: DispatchWorkItem?
    private var autoHealAttempts: Int = 0
    private var autoHealPendingScopes: Set<String> = []

    private lazy var durableInboxStore = E2eeDurableInboxStore(database: database)
    private let durableApplyLock = NSLock()
    private var blockedDurableScopes: Set<String> = []
    private var awaitingWelcomeSyncScopes: Set<String> = []
    private var acceptedAuthoritativeGenerations: [String: UInt64] = [:]
    private var enqueuedDurableEvents: Set<String> = []
    private var scheduledDurableDrains: Set<String> = []
    /// Event-driven completion waiters fired (outside `durableApplyLock`, after `lease.release()`)
    /// when a `drainKey` finishes draining (`scheduleNext == false` or `!admitted`).
    private var durableDrainWaiters: [String: [() -> Void]] = [:]

    /// Passive per-sync-page telemetry accumulator for `crypto_apply_ms` & `db_persist_ms`
    /// across async durable drain turns. Never blocks or alters sync execution.
    private final class SyncPageTelemetryRun: @unchecked Sendable {
        private let lock = NSLock()
        let context: SyncTelemetryRequestContext
        let scopeSyncSpan: StartupPhaseToken?
        let returnedEvents: Int
        let httpStatus: Int?
        private var outcome: SyncTelemetryResult
        private var finalized = false

        init(
            context: SyncTelemetryRequestContext,
            scopeSyncSpan: StartupPhaseToken?,
            returnedEvents: Int,
            outcome: SyncTelemetryResult = .success,
            httpStatus: Int?
        ) {
            self.context = context
            self.scopeSyncSpan = scopeSyncSpan
            self.returnedEvents = returnedEvents
            self.outcome = outcome
            self.httpStatus = httpStatus
        }

        func setOutcome(_ outcome: SyncTelemetryResult) {
            lock.lock()
            self.outcome = outcome
            lock.unlock()
        }

        func addCryptoApplyMs(_ ms: Double) {
            guard ms > 0 else { return }
            context.handle.addCryptoApplyMs(ms)
        }

        func addDbPersistMs(_ ms: Double) {
            guard ms > 0 else { return }
            context.handle.addDbPersistMs(ms)
        }

        func finalize(overrideResult: SyncTelemetryResult? = nil) {
            lock.lock()
            guard !finalized else {
                lock.unlock()
                return
            }
            finalized = true
            let finalResult = overrideResult ?? outcome
            lock.unlock()

            let finalEvents = finalResult == .success ? returnedEvents : 0
            context.handle.finish(
                result: finalResult,
                returnedEvents: finalEvents,
                httpStatus: httpStatus
            )
            scopeSyncSpan?.end()
        }
    }
    private var activeSyncPageRunsByDrainKey: [String: [SyncPageTelemetryRun]] = [:]
    private var activeSyncPageRuns: [ObjectIdentifier: SyncPageTelemetryRun] = [:]
    /// Coalesced LKG backup counters for application decrypt batches: captured once per
    /// scope drain or every `lkgCoalesceMessageThreshold` messages during large catch-ups.
    /// Guarded by `durableApplyLock`.
    static let lkgCoalesceMessageThreshold = 500
    private var pendingLkgDecryptedCountByScope: [String: Int] = [:]
    private var pendingLkgCursorByScope: [String: MlsLkgCursorSnapshot] = [:]
    private let lkgBackupQueue = DispatchQueue(label: "io.ermis.e2e.lkg-backup", qos: .utility)

    private let readinessLock = NSLock()
    private var readinessByCid: [String: E2eeChannelReadiness] = [:]
    private var dormantBootstrapScopes = Set<String>()
    private var bootstrapStartedAt: [String: TimeInterval] = [:]
    private var lastBootstrapConnectionId: String?
    private var activeBootstrapCid: String?
    private var prioritySyncRequestedCids: Set<String> = []
    private var foregroundProofs: Set<String> = []
    private var missingGroupRecoveryAttempted: Set<String> = []
    private var readinessCallbacks: [String: [(E2eeChannelReadiness) -> Void]] = [:]

    /// Bootstrap owns each scope until catch-up. The mutation executor still owns all
    /// native writes, including those from a foreground invitation's network turn.
    private let bootstrapQueue = E2eeBootstrapQueue()

    private var membershipRefresh: E2eeMembershipRefreshCoordinator?

    /// Mark an in-flight local invite accept before the HTTP request finishes so an
    /// early WebSocket accept notification still receives foreground priority.
    @discardableResult
    func beginLocalInviteAccept(in cid: ChannelId) -> UUID {
        bootstrapQueue.markLocalAccept(mlsGroupCid(for: cid))
    }

    func cancelLocalInviteAccept(in cid: ChannelId, token: UUID) {
        bootstrapQueue.clearLocalAccept(mlsGroupCid(for: cid), token: token)
    }

    struct LocalInviteRejectContext {
        let accountId: String?
        let pendingMembershipCreatedAt: Date?
        let preRejectWelcomeIds: Set<String>
    }

    func beginLocalInviteReject(in cid: ChannelId) -> LocalInviteRejectContext {
        let accountId = mlsClient.userId
        let scopeCid = mlsGroupCid(for: cid).rawValue
        var pendingCreatedAt: Date?
        e2eReadContext.performAndWait {
            guard let channel = ChannelDTO.load(cid: cid, context: e2eReadContext),
                  let membership = channel.membership,
                  accountId == nil || membership.user.userId == accountId,
                  membership.channelRoleRaw == MemberRole.pending.rawValue else { return }
            pendingCreatedAt = membership.memberCreatedAt?.bridgeDate
        }
        let welcomeIds: Set<String>
        if let accountId {
            welcomeIds = (try? durableInboxStore.unappliedWelcomeEventIds(
                accountId: accountId,
                scopeCid: scopeCid
            )) ?? []
        } else {
            welcomeIds = []
        }
        return LocalInviteRejectContext(
            accountId: accountId,
            pendingMembershipCreatedAt: pendingCreatedAt,
            preRejectWelcomeIds: welcomeIds
        )
    }

    func completeLocalInviteReject(in cid: ChannelId, context: LocalInviteRejectContext) {
        let effectiveAccountId = context.accountId ?? mlsClient.userId
        try? database.writeAndWait { session in
            guard let channel = session.channel(cid: cid) else { return }
            if let membership = channel.membership {
                if let effectiveAccountId, membership.user.userId != effectiveAccountId { return }
                guard membership.channelRoleRaw == MemberRole.pending.rawValue else { return }
                if let captured = context.pendingMembershipCreatedAt,
                   let current = membership.memberCreatedAt?.bridgeDate,
                   current > captured {
                    return
                }
                channel.members.remove(membership)
                channel.membership = nil
            }
            channel.queries.removeAll()
            session.removeChannels(cids: [cid])
        }

        guard let accountId = effectiveAccountId, mlsClient.userId == accountId else { return }
        let owner = sessionProgress.owner
        let scopeCid = mlsGroupCid(for: cid).rawValue
        let operation = BlockOperation { [weak self] in
            guard let self, self.sessionProgress.owns(owner), self.mlsClient.userId == accountId else { return }
            do {
                if !context.preRejectWelcomeIds.isEmpty {
                    try self.durableInboxStore.discardUnappliedWelcomes(
                        accountId: accountId,
                        scopeCid: scopeCid,
                        eventIds: context.preRejectWelcomeIds
                    )
                }
                var hasNewerMembership = false
                self.e2eReadContext.performAndWait {
                    if let channel = ChannelDTO.load(cid: cid, context: self.e2eReadContext),
                       let membership = channel.membership,
                       membership.user.userId == accountId,
                       membership.isJoined || membership.channelRoleRaw == MemberRole.pending.rawValue {
                        if let captured = context.pendingMembershipCreatedAt,
                           let current = membership.memberCreatedAt?.bridgeDate {
                            hasNewerMembership = current > captured
                        } else {
                            hasNewerMembership = true
                        }
                    }
                }
                guard !hasNewerMembership else { return }
                if self.mlsClient.isGroupLoaded(cid: cid.rawValue) || self.mlsClient.hasRetiredLegacyBinding(cid: cid.rawValue) {
                    try self.mlsClient.deleteGroup(cid: cid.rawValue)
                }
                self.clearRealtimeState(forCids: [cid.rawValue], scope: scopeCid)
                self.durableApplyLock.lock()
                self.blockedDurableScopes.remove(scopeCid)
                self.awaitingWelcomeSyncScopes.remove("\(accountId)|\(scopeCid)")
                self.durableApplyLock.unlock()
                self.setRetainedReplayBlock(scopeCid, blocked: false)
                self.retireInventoryChannel(cid)
                self.membershipRefresh?.invalidate(cid)
            } catch {
                log.error(
                    "[MLS] state=local_invite_reject_cleanup_failed " + PrivacySafeLogMetadata.errorFields(error),
                    subsystems: .mls
                )
            }
        }
        enqueueGroupOperation(operation, cidString: cid.rawValue)
    }

    func recordAuthoritativeGroupGeneration(_ generation: UInt64, for scopeCid: String) {
        durableApplyLock.lock()
        let existing = acceptedAuthoritativeGenerations[scopeCid] ?? 0
        acceptedAuthoritativeGenerations[scopeCid] = max(existing, generation)
        durableApplyLock.unlock()
    }

    func authoritativeGroupGeneration(for scopeCid: String) -> UInt64? {
        durableApplyLock.lock()
        defer { durableApplyLock.unlock() }
        return acceptedAuthoritativeGenerations[scopeCid]
    }

    /// Persists the `AcceptInviteResponseBody` returned by `POST /invites/{type}/{id}/accept`
    /// (`channel.e2ee_invite_join_mode`, `mls_enabled`, `mls_epoch`, `e2ee.group_generation`)
    /// into Core Data and kicks off Welcome-first -> External Join reconciliation for E2EE channels.
    ///
    /// Shared by both `ChannelUpdater.acceptInvite` and `ErmisClient.acceptInvite`.
    func completeAcceptInvite(
        cid: ChannelId,
        response: AcceptInviteResponseBody,
        acceptToken: UUID,
        completion: ((Error?) -> Void)? = nil
    ) {
        let authoritativeGen = response.effectiveGroupGeneration
        let scopeCid = mlsGroupCid(for: cid).rawValue
        if let authoritativeGen {
            recordAuthoritativeGroupGeneration(authoritativeGen, for: scopeCid)
        }

        if let channelDetail = response.channel {
            let currentUserId = mlsClient.userId
            database.write({ session in
                let dto = try session.saveChannel(payload: channelDetail, query: nil, cache: nil)
                if channelDetail.mlsEnabled, let authoritativeGen {
                    dto.mlsGroupGeneration = NSNumber(value: authoritativeGen)
                }
                let resolvedUserId = currentUserId ?? session.currentUser?.user(of: cid.projectId)?.userId
                if let resolvedUserId,
                   let memberPayload = channelDetail.members?.first(where: { $0.userId == resolvedUserId }) {
                    let savedMember = try session.saveMember(
                        payload: memberPayload,
                        channelId: channelDetail.cid,
                        query: nil,
                        cache: nil
                    )
                    dto.membership = savedMember
                    dto.members.insert(savedMember)
                }
            }, completion: { [weak self] _ in
                guard let self else {
                    completion?(nil)
                    return
                }
                guard channelDetail.mlsEnabled else {
                    self.cancelLocalInviteAccept(in: cid, token: acceptToken)
                    completion?(nil)
                    return
                }
                self.reconcileAcceptedMembership(
                    in: cid,
                    locallyAccepted: true,
                    localAcceptToken: acceptToken,
                    authoritativeGroupGeneration: authoritativeGen
                )
                completion?(nil)
            })
            return
        }

        // Backward-compatible path when an older server returns an empty `{}` or empty body.
        var isMlsEnabled = false
        database.viewContext.performAndWait {
            if let dto = ChannelDTO.load(cid: cid, context: self.database.viewContext) {
                isMlsEnabled = dto.mlsEnabled
            }
        }
        if isMlsEnabled, let authoritativeGen {
            database.write { session in
                if let dto = session.channel(cid: cid) {
                    dto.mlsGroupGeneration = NSNumber(value: authoritativeGen)
                }
            }
        }
        guard isMlsEnabled else {
            cancelLocalInviteAccept(in: cid, token: acceptToken)
            completion?(nil)
            return
        }
        reconcileAcceptedMembership(
            in: cid,
            locallyAccepted: true,
            localAcceptToken: acceptToken,
            authoritativeGroupGeneration: authoritativeGen
        )
        completion?(nil)
    }

    /// Also used by local accept when realtime delivery is missing or arrives later.
    func reconcileAcceptedMembership(
        in cid: ChannelId,
        locallyAccepted: Bool = false,
        localAcceptToken: UUID? = nil,
        authoritativeGroupGeneration: UInt64? = nil
    ) {
        let scope = mlsGroupCid(for: cid)
        if let authoritativeGroupGeneration {
            recordAuthoritativeGroupGeneration(authoritativeGroupGeneration, for: scope.rawValue)
        }
        if locallyAccepted {
            if bootstrapQueue.ownsForegroundInvitation(scope) {
                return
            }
            if let localAcceptToken, bootstrapQueue.hasHandledLocalAccept(scope, token: localAcceptToken) {
                return
            }
        }
        bootstrapQueue.requireInvitationSync(scope, locallyAccepted: locallyAccepted, localAcceptToken: localAcceptToken)
        membershipRefresh?.refresh(scope, recheckIfInFlight: true)
    }

    /// Dedicated private-queue context for E2EE decrypt reads (decrypt cache + pending-message
    /// lookups). Kept separate from `backgroundReadOnlyContext` — which the synchronous
    /// send/encrypt path blocks via `waitUntilFinished` — so a decrypt running on the mutation executor
    /// can never deadlock against an in-flight send, while still keeping reads off the main thread.
    private lazy var e2eReadContext: NSManagedObjectContext = {
        let context = database.newBackgroundContext()
        context.automaticallyMergesChangesFromParent = true
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        return context
    }()
    
    init(database: DatabaseContainer,
         eventNotificationCenter: EventNotificationCenter,
         mlsClient: MlsClient,
         apiClient: APIClient,
         unifiedSyncScheduler: UnifiedSyncScheduler = UnifiedSyncScheduler(),
         unifiedSyncSchedulerEnabled: Bool = true) {
        self.database = database
        self.apiClient = apiClient
        self.mlsClient = mlsClient
        self.eventNotificationCenter = eventNotificationCenter
        self.unifiedSyncScheduler = unifiedSyncScheduler
        self.unifiedSyncSchedulerEnabled = unifiedSyncSchedulerEnabled
        self.eventController = EventsController(notificationCenter: eventNotificationCenter)
        if let encoder = apiClient.encoder as? DefaultRequestEncoder {
            encoder.mlsProofAuthorizer = MlsRequestProofAuthorizer(session: apiClient.session) { [weak self] in
                guard let self else { throw ClientError.MlsNoIdentityError() }
                return try self.performMlsMutation(cidString: "__identity__") {
                    guard let identity = self.mlsClient.identity, let user = self.mlsClient.userId,
                        let device = self.mlsClient.currentDeviceId else { throw ClientError.MlsNoIdentityError() }
                    let current: () throws -> Void = { [weak self] in
                        guard let self, self.mlsClient.userId == user, self.mlsClient.currentDeviceId == device,
                            self.mlsClient.identity === identity else { throw ClientError.Unexpected("MLS proof owner changed") }
                    }
                    return MlsRequestProofOwner(userId: user, deviceId: device, publicKey: identity.signaturePublicKey(),
                        assertCurrent: current,
                        registrationSignature: { device, project, issued in
                            try self.performMlsMutation(cidString: "__identity__") { try current(); return try identity.deviceRegistrationSignature(deviceId: device, projectId: project, issuedAt: issued) }
                        }, sign: { context in
                            try self.performMlsMutation(cidString: "__identity__") { try current(); return try identity.lorRequestSignature(contextJson: context) }
                        })
                }
            }
        }

        mlsClient.archiveCaptureHandler = { [weak self] cid, generation, group, role in
            guard let recovery = self?.archiveRecovery else { return }
            do { try recovery.capture(cid: cid, generation: generation, group: group, role: role) }
            catch { log.error("archive_upload stage=capture_failed reason=storage_or_key", subsystems: .mls) }
        }
        mlsClient.installMutationExecutorAssertion { [weak mutationExecutor] in
            mutationExecutor?.assertIsExecuting()
        }
        mutationExecutor.scopeLeaseCoordinator = parallelSyncScheduler.leaseCoordinator
        membershipRefresh = E2eeMembershipRefreshCoordinator(
            database: database,
            currentSession: { [weak self] in
                guard let self, let accountId = self.mlsClient.userId,
                      let deviceId = self.mlsClient.currentDeviceId else { return nil }
                return .init(accountId: accountId, deviceId: deviceId)
            },
            fetch: { [weak self] cid, completion in
                self?.apiClient.request(
                    endpoint: .updateChannel(query: .init(cid: cid, pageSize: 0, membersLimit: 0, watchersLimit: 0)),
                    completion: completion
                )
            },
            publish: { [weak self] event, completion in
                self?.eventNotificationCenter.process(event, completion: completion)
            },
            finished: { [weak self] cid, result in
                guard let self else { return }
                switch result {
                case .success: self.enqueueAcceptedMembership(for: cid)
                case .failure:
                    _ = self.bootstrapQueue.takeLocalAccept(cid)
                    if self.observedScopeMembership(cid.rawValue) == false {
                        self.sessionProgress.excludeScope(cid.rawValue, owner: self.sessionProgress.owner)
                    }
                    self.setReadiness(.needsRetry, for: cid.rawValue)
                }
            }
        )
        eventController.delegate = self
        previewRequestHandlerId = E2eeAttachmentPreviewCache.shared.registerPreviewRequestHandler { [weak self] attachmentId, opaqueURL in
            self?.requestTimelinePreviewHydration(attachmentId: attachmentId, opaqueURL: opaqueURL)
        }
    }

    deinit {
        if let previewRequestHandlerId {
            E2eeAttachmentPreviewCache.shared.removePreviewRequestHandler(previewRequestHandlerId)
        }
        finalizeAllPendingSyncPageTelemetryRuns(overrideResult: nil)
    }

    private func resolveCanonicalSyncTrigger(for legacyTrigger: String) -> SyncTelemetryTrigger {
        switch legacyTrigger {
        case "connection_established":
            return syncStartupTelemetry?.startupSyncTrigger() ?? .websocketReconnect
        case "bootstrap_continuation":
            return syncStartupTelemetry?.startupSyncTrigger() ?? .coldLogin
        case "coalesced_full_sync":
            syncLock.lock()
            let preserved = pendingFullSyncTrigger
            syncLock.unlock()
            return preserved ?? syncStartupTelemetry?.startupSyncTrigger() ?? .manualRefresh
        case "progress_retry", "explicit":
            return .manualRefresh
        default:
            return .manualRefresh
        }
    }

    private func makeTelemetrySyncEndpoint(
        cursors: [String: ScopeSyncCursorPayload],
        limit: Int = 100,
        removedCursor: RemovedSyncCursorPayload? = nil,
        trigger: SyncTelemetryTrigger,
        coalescedCount: Int = 0,
        enqueuedAtMs: Double? = nil
    ) -> (
        endpoint: Endpoint<E2eSyncPayload>,
        telemetryContext: SyncTelemetryRequestContext?,
        scopeSyncSpan: StartupPhaseToken?
    ) {
        let body = E2eSyncRequestBody(cursors: cursors, limit: limit, removedCursor: removedCursor)
        var endpoint = Endpoint<E2eSyncPayload>.e2eSync(body: body)
        guard let telemetry = syncStartupTelemetry else {
            return (endpoint, nil, nil)
        }
        let syncKind = SyncStartupTelemetry.classifySyncKind(for: .e2eSync) ?? .globalSync
        let scopeKey = SyncStartupTelemetry.scopeKey(for: cursors.keys)
        let handle = telemetry.beginSyncCall(
            syncKind: syncKind,
            trigger: trigger,
            scopeCount: cursors.count,
            scopeKey: scopeKey,
            coalescedCount: coalescedCount
        )
        let ctx = SyncTelemetryRequestContext(
            telemetry: telemetry,
            handle: handle,
            enqueuedAtMs: enqueuedAtMs,
            deferRecording: true
        )
        endpoint.localSyncTelemetryContext = ctx
        let span = telemetry.beginStartupPhase(.scopeSync)
        return (endpoint, ctx, span)
    }

    private func addSyncDrainTimings(drainKey: String, cryptoApplyMs: Double = 0, dbPersistMs: Double = 0) {
        guard cryptoApplyMs > 0 || dbPersistMs > 0 else { return }
        durableApplyLock.lock()
        let activeRun = activeSyncPageRunsByDrainKey[drainKey]?.first
        durableApplyLock.unlock()
        if cryptoApplyMs > 0 { activeRun?.addCryptoApplyMs(cryptoApplyMs) }
        if dbPersistMs > 0 { activeRun?.addDbPersistMs(dbPersistMs) }
    }

    private func attachSyncPageRun(_ run: SyncPageTelemetryRun, toDrainKeys drainKeys: Set<String>) {
        guard !drainKeys.isEmpty else { return }
        let runId = ObjectIdentifier(run)
        durableApplyLock.lock()
        activeSyncPageRuns[runId] = run
        for key in drainKeys {
            if activeSyncPageRunsByDrainKey[key]?.contains(where: { $0 === run }) != true {
                activeSyncPageRunsByDrainKey[key, default: []].append(run)
            }
        }
        durableApplyLock.unlock()
    }

    private func awaitSyncPageRunDrain(_ run: SyncPageTelemetryRun, forDrainKeys drainKeys: Set<String>) {
        guard !drainKeys.isEmpty else {
            run.finalize()
            return
        }
        let runId = ObjectIdentifier(run)
        whenDurableDrainsSettle(drainKeys: drainKeys) { [weak self] in
            if let self {
                self.durableApplyLock.lock()
                self.activeSyncPageRuns.removeValue(forKey: runId)
                for key in drainKeys {
                    self.activeSyncPageRunsByDrainKey[key]?.removeAll { $0 === run }
                    if self.activeSyncPageRunsByDrainKey[key]?.isEmpty == true {
                        self.activeSyncPageRunsByDrainKey.removeValue(forKey: key)
                    }
                }
                self.durableApplyLock.unlock()
            }
            run.finalize()
        }
    }

    private func finalizeAllPendingSyncPageTelemetryRuns(overrideResult: SyncTelemetryResult?) {
        durableApplyLock.lock()
        let runs = Array(activeSyncPageRuns.values)
        activeSyncPageRuns.removeAll()
        activeSyncPageRunsByDrainKey.removeAll()
        durableApplyLock.unlock()
        for run in runs {
            run.finalize(overrideResult: overrideResult)
        }
    }

    private lazy var mlsRolloutTelemetryBuffer = E2eeMlsRolloutTelemetryBuffer { [weak self] observations, completion in
        guard let self else {
            completion()
            return
        }
        self.apiClient.request(endpoint: .reportMlsRolloutTelemetry(observations: observations)) { result in
            if case .failure = result {
                log.error("[MLS] state=rollout_telemetry_failed reason=transport_error", subsystems: .mls)
            }
            completion()
        }
    }

    private func emitMlsRolloutMetric(_ observation: E2eeMlsRolloutMetricObservation) {
        mlsRolloutControls.metricObserver?(observation)
        guard mlsRolloutControls.clientTelemetryEnabled else { return }
        if mlsRolloutTelemetryBuffer.record(observation) == .droppedQueueFull {
            log.error("[MLS] state=rollout_telemetry_failed reason=queue_full", subsystems: .mls)
        }
    }
    
    func eventsController(_ controller: EventsController, didReceiveEvent event: any Event) {
        if let invitation = event as? E2eeInviteAcceptedSignalEvent, invitation.targetUserId == mlsClient.userId {
            bootstrapQueue.requireInvitationSync(mlsGroupCid(for: invitation.cid))
        }
        if membershipRefresh?.handleMemberEvent(event, cachedMlsEnabled: { [weak self] cid in
            guard let self else { return false }
            var enabled = false
            self.database.viewContext.performAndWait {
                enabled = ChannelDTO.load(cid: cid, context: self.database.viewContext)?.mlsEnabled == true
            }
            return enabled
        }) == true { return }
        if let connection = event as? ConnectionStatusUpdated {
            markConnectionLifecycleTransition(state: connection.webSocketConnectionState)
        }
        if E2eeFullSyncTriggerPolicy.shouldRunFullSync(for: event) {
            performE2eSync(trigger: "connection_established")
            if let connection = event as? ConnectionStatusUpdated,
               case .connected(let id) = connection.webSocketConnectionState {
                resumeBootstrapAfterConnection(id)
            }
            reconcileKeyPackageInventory(reason: "manual", trigger: "connection")
        } else if let event = event as? HealthCheckEvent {
            handleHealthCheckEvent(event)
        } else if let event = event as? KeyPackageRefillEvent {
            if let currentDeviceId = mlsClient.currentDeviceId,
               !currentDeviceId.isEmpty,
               event.deviceId != currentDeviceId {
                return
            }
            reconcileKeyPackageInventory(reason: "manual", trigger: "demand")
        } else if let event = event as? MessageNewEvent {
            decryptNewMessageEventIfNeeded(
                message: event.message,
                cid: event.cid,
                canonicalMessageSequence: event.canonicalMessageSequence
            )
        } else if let event = event as? NotificationMessageNewEvent {
            decryptNewMessageEventIfNeeded(
                message: event.message,
                cid: event.cid,
                canonicalMessageSequence: event.canonicalMessageSequence
            )
        } else if let event = event as? MessageUpdatedEvent {
            decryptUpdatedMessageEventIfNeeded(message: event.message, cid: event.cid)
        } else if let event = event as? MLSEvent {
            handleMlsEvent(event)
        } else if let event = event as? GiPublicationRequestedEvent {
            reconcileGiPublication(cid: event.cid)
        } else if let event = event as? GroupInfoRefreshRequestedEvent {
            handleGroupInfoRefreshRequested(event)
        } else if let event = event as? GroupInfoUploadedEvent {
            handleGroupInfoUploaded(event)
        } else if let event = event as? MemberRemovedEvent {
            handleNotificationMemberRemoveEvent(event)
        } else if let event = event as? ChannelUpdatedEvent {
            handleChannelUpdatedEvent(event)
        } else if let event = event as? ChannelDeletedEvent {
            retireInventoryChannel(event.cid, topics: event.topicCids)
        } else if let event = event as? NotificationInviteRespondBackEvent {
            switch event.respondBackType {
            case .accept:
                handleNotificationInviteAcceptedEvent(event)
            case .reject:
                handleNotificationInviteRejectedEvent(event)
            case .skip:
                handleNotificationInviteSkippedEvent(event)
            case .messagingReject:
                break
            }
        } else if let event = event as? E2eeInviteRejectedSignalEvent {
            handleInviteRejectedSignalEvent(event)
        }
    }
    
    static func shouldSyncOnLiveE2eeUpgrade(
        mlsEnabled: Bool,
        deletedAt: Date?,
        channelType: ChannelType,
        isJoinedMember: Bool
    ) -> Bool {
        mlsEnabled && deletedAt == nil && channelType != .topic && isJoinedMember
    }

    private func handleChannelUpdatedEvent(_ event: ChannelUpdatedEvent) {
        let isJoinedMember = event.channel.membership.map {
            $0.isJoined && !$0.isBannedFromChannel && !$0.isBlockedFromChannel
        } ?? false
        guard Self.shouldSyncOnLiveE2eeUpgrade(
            mlsEnabled: event.channel.mlsEnabled,
            deletedAt: event.channel.deletedAt,
            channelType: event.cid.type,
            isJoinedMember: isJoinedMember
        ) else { return }
        let scope = mlsGroupCid(for: event.cid)
        if isRealtimeAwaitingPostConnectSync(scope.rawValue) || !mlsClient.isGroupLoaded(cid: scope.rawValue) {
            if shouldTriggerPostConnectScopedSync(scopeCid: scope.rawValue) {
                performE2eChannelSync(cid: scope, telemetryTrigger: .channelGap)
            }
        }
    }

    private func handleNotificationInviteAcceptedEvent(_ event: NotificationInviteRespondBackEvent) {
        guard event.mlsEnabled else { return }
        let trace = E2eeJoinTrace.Context(cid: event.cid.rawValue)
        trace.info(
            stage: "invite_accepted",
            source: "websocket",
            receipt: joinReceiptTraceStatus(for: event.cid.rawValue),
            groupLoaded: mlsClient.isGroupLoaded(cid: event.cid.rawValue)
        )
        // Use the same pre-sync -> typed fallback -> post-sync coordinator as
        // startup. This also retries a durable prerequisite recorded while the
        // invitation was still pending; no timer or generic-error fallback.
        if event.member.userId == mlsClient.userId {
            reconcileAcceptedMembership(in: event.cid)
        }
    }
    
    private func handleNotificationInviteRejectedEvent(_ event: NotificationInviteRespondBackEvent) {
        guard event.mlsEnabled, let accountId = mlsClient.userId else { return }
        enqueueInviteRejection(cid: event.cid, userId: event.member.userId, rejectedAt: event.createdAt, accountId: accountId)
    }

    private func handleInviteRejectedSignalEvent(_ event: E2eeInviteRejectedSignalEvent) {
        guard let accountId = mlsClient.userId else { return }
        enqueueInviteRejection(cid: event.cid, userId: event.targetUserId, rejectedAt: event.createdAt, accountId: accountId)
    }

    private func enqueueInviteRejection(cid: ChannelId, userId: String, rejectedAt: Date, accountId: String) {
        let owner = sessionProgress.owner
        let operation = BlockOperation { [weak self] in
            guard let self, self.sessionProgress.owns(owner), self.mlsClient.userId == accountId else { return }
            do {
                try self.handleInviteRejection(cid: cid, userId: userId, rejectedAt: rejectedAt)
            } catch {
                log.error("[MLS] state=invite_reject_cleanup_failed " + PrivacySafeLogMetadata.errorFields(error),
                          subsystems: .mls)
            }
        }
        enqueueGroupOperation(operation, cidString: cid.rawValue)
    }

    /// Called by the serialized realtime operation and by the ordered scope drain.
    private func handleInviteRejection(cid: ChannelId, userId: String, rejectedAt: Date) throws {
        mutationExecutor.assertIsExecuting()
        guard let accountId = mlsClient.userId else { return }
        let scopeCid = mlsGroupCid(for: cid).rawValue
        if userId == accountId {
            try durableInboxStore.discardUnappliedWelcomes(accountId: accountId,
                scopeCid: scopeCid, through: rejectedAt)
        }
        guard !isObsoleteMemberRemoval(cid: cid, userId: userId, removedAt: rejectedAt) else { return }
        if userId == accountId {
            guard removedChannelDisposition(cid: cid, removedAt: rejectedAt, removalType: "invite_rejected") != .keep
            else { return }
            if mlsClient.isGroupLoaded(cid: cid.rawValue) || mlsClient.hasRetiredLegacyBinding(cid: cid.rawValue) {
                try mlsClient.deleteGroup(cid: cid.rawValue)
            }
            clearRealtimeState(forCids: [cid.rawValue], scope: scopeCid)
            durableApplyLock.lock()
            blockedDurableScopes.remove(scopeCid)
            awaitingWelcomeSyncScopes.remove("\(accountId)|\(scopeCid)")
            durableApplyLock.unlock()
            setRetainedReplayBlock(scopeCid, blocked: false)
            retireInventoryChannel(cid)
            membershipRefresh?.invalidate(cid)
        } else {
            guard let group = try? mlsClient.loadGroup(with: cid.rawValue),
                  !group.membersByUserId(userId: userId).isEmpty else { return }
            try database.writeAndWait { session in
                session.savePendingRemoveMember(userId: userId, channelCid: cid.rawValue)
            }
        }
    }
    
    private func handleNotificationInviteSkippedEvent(_ event: NotificationInviteRespondBackEvent) {
        // No protocol catch-up for another user's invitation response.
        // New membership admission is handled only by the acceptance path.
    }
    
    private func handleNotificationMemberRemoveEvent(_ event: MemberRemovedEvent) {
        if isObsoleteMemberRemoval(cid: event.cid, userId: event.member.userId, removedAt: event.createdAt) {
            log.debug("[MLS] state=member_removed_ignored reason=newer_membership source=websocket", subsystems: .mls)
            return
        }
        let targetUserId = event.member.userId
        let cidString = event.cid.rawValue

        // Current user was removed (or self-left) → delete local MLS group.
        if targetUserId == mlsClient.userId {
            retireInventoryChannel(event.cid, topics: event.topicCids)
            membershipRefresh?.invalidate(event.cid)
            if let scope = groupInfoRepairScope {
                groupInfoRepairCoordinator.clearRemoved(scope: scope, cid: cidString)
            }
            let trace = E2eeJoinTrace.Context(cid: cidString)
            let groupLoaded = mlsClient.isGroupLoaded(cid: cidString)
            trace.info(
                stage: "current_user_removed",
                source: "websocket",
                receipt: joinReceiptTraceStatus(for: cidString),
                groupLoaded: groupLoaded
            )
            guard groupLoaded || mlsClient.hasRetiredLegacyBinding(cid: cidString) else {
                trace.info(
                    stage: "local_group_delete_finished",
                    source: "websocket",
                    result: "already_missing",
                    receipt: joinReceiptTraceStatus(for: cidString),
                    groupLoaded: false
                )
                return
            }
            do {
                log.debug("[MLS] state=current_user_removed action=delete_group", subsystems: .mls)
                try deleteGroup(cid: cidString)
                try deleteGroups(cids: event.topicCids.map { $0.rawValue })
                trace.info(
                    stage: "local_group_delete_finished",
                    source: "websocket",
                    result: "deleted",
                    receipt: joinReceiptTraceStatus(for: cidString),
                    groupLoaded: mlsClient.isGroupLoaded(cid: cidString)
                )
            } catch {
                trace.failure(
                    stage: "local_group_delete_failed",
                    source: "websocket",
                    error: error,
                    receipt: joinReceiptTraceStatus(for: cidString),
                    groupLoaded: mlsClient.isGroupLoaded(cid: cidString)
                )
                log.error(
                    "[MLS] state=group_delete_failed reason=current_user_removed \(PrivacySafeLogMetadata.errorFields(error))",
                    subsystems: .mls
                )
            }
            return
        }

        // Admin kick already has an MLS commit in the standard remove flow → no extra cleanup.
        guard event.isSelfLeave else { return }

        // Another user self-left → queue ghost cleanup.
        database.write { session in
            session.savePendingRemoveMember(userId: targetUserId, channelCid: cidString)
        }
        log.debug("[E2E] state=pending_eviction_saved reason=member_self_left", subsystems: .mls)

        // The next explicit membership mutation bundles this pending ghost.
    }
    
    private func handleMlsEvent(_ mlsEvent: MLSEvent) {
        let mlsProtocol = mlsEvent.mlsProtocol
        let cid = mlsEvent.cid.rawValue
        let trace = E2eeJoinTrace.Context(cid: cid)
        let targetedAtCurrentUser = mlsProtocol.targetUserIds.map { targetUserIds in
            mlsClient.userId.map(targetUserIds.contains) ?? false
        }
        trace.info(
            stage: "protocol_received",
            source: "websocket",
            protocolType: mlsProtocol.type.rawValue,
            receipt: joinReceiptTraceStatus(for: cid),
            groupLoaded: mlsClient.isGroupLoaded(cid: cid),
            targetedAtCurrentUser: targetedAtCurrentUser,
            eventEpoch: mlsProtocol.epoch
        )
        let assertOwner = captureHistorySessionOwner()
        let groupCid = mlsGroupCid(for: mlsEvent.cid)
        let op = BlockOperation { [weak self] in
            guard let self, (try? assertOwner()) != nil else { return }
            if mlsProtocol.user.id == mlsClient.userId,
               let deviceId = mlsProtocol.deviceId, deviceId == mlsClient.currentDeviceId,
               mlsClient.loadPendingGenerationJoin(cid: groupCid.rawValue) == nil,
               (try? self.hasNoPendingMembershipMutation(groupCid)) == true,
               let marker = mlsClient.loadGenerationMarker(cid: groupCid.rawValue), marker.status == "active",
               marker.generation == UInt64(exactly: mlsProtocol.groupGeneration),
               (marker.generation == 0 || marker.groupId == mlsProtocol.groupId.map { Data($0) }),
               let epoch = try? self.mlsClient.loadGroup(with: groupCid.rawValue).epoch(),
               let eventEpoch = UInt64(exactly: mlsProtocol.epoch), epoch >= eventEpoch {
                trace.info(
                    stage: "protocol_ignored",
                    source: "websocket",
                    protocolType: mlsProtocol.type.rawValue,
                    result: "ignored",
                    reason: "current_device",
                    groupLoaded: mlsClient.isGroupLoaded(cid: cid),
                    eventEpoch: mlsProtocol.epoch
                )
                log.debug("[MLS] ignored event from self", subsystems: .mls)
                return
            }
            self.durableApplyLock.lock()
            let isBlocked = self.blockedDurableScopes.contains(cid)
            self.durableApplyLock.unlock()
            guard !isBlocked else {
                // A newly delivered canonical predecessor can unblock a local gap. Retry
                // the same durable ordered prefix once for new input, never HTTP polling.
                if let envelope = mlsEvent.protocolEnvelope, let account = self.mlsClient.userId {
                    do {
                        _ = try self.durableInboxStore.persistPage(accountId: account, scopeCid: groupCid.rawValue,
                            events: [envelope], hasMore: false, nextCursor: nil)
                        self.scheduleDurableDrain(cid: groupCid, cidString: groupCid.rawValue, resetProtocolBlock: true)
                    } catch { self.blockDurableScope(groupCid.rawValue, eventId: envelope.eventId, error: error) }
                }
                trace.info(
                    stage: "protocol_deferred",
                    source: "websocket",
                    protocolType: mlsProtocol.type.rawValue,
                    result: "pending",
                    reason: "durable_repair",
                    groupLoaded: self.mlsClient.isGroupLoaded(cid: cid),
                    eventEpoch: mlsProtocol.epoch
                )
                log.error("[MLS] state=realtime_protocol_blocked reason=durable_repair", subsystems: .mls)
                return
            }
            do {
                switch mlsEvent.mlsProtocol.type {
                case .commit, .externalCommit:
                    // Legacy unbound notifications are hints only. They must not poison
                    // the canonical outbox envelope that can arrive from the other room.
                    guard mlsEvent.protocolEnvelope != nil else { return }
                    try self.applyRealtimeCommit(mlsEvent, scope: groupCid)
                case .welcome:
                    if mlsProtocol.groupGeneration > 0 {
                        guard let envelope = mlsEvent.protocolEnvelope, let account = self.mlsClient.userId else {
                            throw E2eeSyncApplyError.invalidCommit(reason: "canonical realtime Welcome envelope missing")
                        }
                        _ = try self.durableInboxStore.persistPage(accountId: account, scopeCid: groupCid.rawValue,
                            events: [envelope], hasMore: false, nextCursor: nil)
                        self.scheduleDurableDrain(cid: groupCid, cidString: groupCid.rawValue)
                        return
                    }
                    if let targetUserIds = mlsProtocol.targetUserIds,
                       let currentUserId = mlsClient.userId,
                       !targetUserIds.contains(currentUserId) {
                        trace.info(
                            stage: "welcome_skipped",
                            source: "websocket",
                            protocolType: mlsProtocol.type.rawValue,
                            result: "skipped",
                            reason: "not_targeted",
                            groupLoaded: self.mlsClient.isGroupLoaded(cid: cid),
                            targetedAtCurrentUser: false,
                            eventEpoch: mlsProtocol.epoch
                        )
                        log.debug("[E2eSync] Skipping welcome not targeted at current user", subsystems: .mls)
                        return
                    }
                    if let targetDeviceIds = mlsProtocol.targetDeviceIds,
                       let currentDeviceId = mlsClient.currentDeviceId,
                       !targetDeviceIds.contains(currentDeviceId) {
                        return
                    }
                    guard let accountId = self.mlsClient.userId else { return }
                    switch self.welcomeAdmission(in: groupCid, accountId: accountId,
                        eventDate: mlsEvent.createdAt, generation: mlsProtocol.groupGeneration, epoch: mlsProtocol.epoch) {
                    case .waiting:
                        if let envelope = mlsEvent.protocolEnvelope {
                            _ = try self.durableInboxStore.persistPage(accountId: accountId, scopeCid: groupCid.rawValue,
                                events: [envelope], hasMore: false, nextCursor: nil)
                        }
                        trace.info(stage: "welcome_deferred", source: "websocket", reason: "membership_pending",
                            eventEpoch: mlsProtocol.epoch)
                        return
                    case .obsolete:
                        return
                    case .admitted:
                        break
                    }
                    guard !self.shouldSkipWelcome(cid: cid, incomingGeneration: mlsProtocol.groupGeneration,
                                                  incomingEpoch: mlsProtocol.epoch) else {
                        trace.info(stage: "welcome_skipped", source: "websocket", result: "skipped", reason: "group_exists",
                            groupLoaded: true, eventEpoch: mlsProtocol.epoch)
                        return
                    }
                    guard let welcome = mlsProtocol.welcome,
                          let ratchetTreeData = mlsProtocol.ratchetTree?.data,
                          let ratchetTree = try? RatchetTree.fromBytes(data: ratchetTreeData) else {
                        trace.info(
                            stage: "welcome_rejected",
                            source: "websocket",
                            protocolType: mlsProtocol.type.rawValue,
                            result: "rejected",
                            reason: "payload_invalid",
                            groupLoaded: self.mlsClient.isGroupLoaded(cid: cid),
                            eventEpoch: mlsProtocol.epoch
                        )
                        return
                    }
                    trace.info(
                        stage: "welcome_processing",
                        source: "websocket",
                        protocolType: mlsProtocol.type.rawValue,
                        receipt: self.joinReceiptTraceStatus(for: cid),
                        groupLoaded: false,
                        targetedAtCurrentUser: targetedAtCurrentUser,
                        eventEpoch: mlsProtocol.epoch
                    )
                    let group = try self.mlsClient.joinWithWelcome(
                        cid: mlsEvent.cid.rawValue,
                        welcome: welcome.data,
                        ratchetTree: ratchetTree,
                        generation: UInt64(mlsProtocol.groupGeneration),
                        groupId: mlsProtocol.groupId.map { Data($0) },
                        expectedEpoch: UInt64(exactly: mlsProtocol.epoch)
                    )
                    let joinedEpoch = group.epoch()
                    let preparedLegacyWelcome = try self.mlsClient.hasPreparedLegacyWelcome(cid: cid)
                    trace.info(
                        stage: "welcome_joined",
                        source: "websocket",
                        protocolType: mlsProtocol.type.rawValue,
                        result: "joined",
                        receipt: self.joinReceiptTraceStatus(for: cid),
                        groupLoaded: true,
                        eventEpoch: mlsProtocol.epoch,
                        localEpoch: joinedEpoch
                    )
                    let anchorSaved: (Error?) -> Void = { [weak self] writeError in
                        guard let self else { return }
                        if let writeError {
                            trace.failure(
                                stage: "welcome_anchor_persist_failed",
                                source: "websocket",
                                error: writeError,
                                protocolType: mlsProtocol.type.rawValue,
                                receipt: self.joinReceiptTraceStatus(for: cid),
                                groupLoaded: self.mlsClient.isGroupLoaded(cid: cid),
                                eventEpoch: mlsProtocol.epoch,
                                localEpoch: joinedEpoch
                            )
                            return
                        }
                        trace.info(
                            stage: "welcome_anchor_persisted",
                            source: "websocket",
                            protocolType: mlsProtocol.type.rawValue,
                            result: "persisted",
                            receipt: self.joinReceiptTraceStatus(for: cid),
                            groupLoaded: true,
                            eventEpoch: mlsProtocol.epoch,
                            localEpoch: joinedEpoch
                        )
                        self.normalizeHistoricalApplications(cid: mlsEvent.cid)
                        self.reDecryptPendingMessages(in: mlsEvent.cid)
                    }
                    if preparedLegacyWelcome {
                        // Keep anchor and binding in one MLS operation. A Core Data completion still
                        // owns the writer and cannot wait for this executor.
                        do {
                            try self.saveMlsGroupJoinedAtAndWait(cidString: cid, epoch: joinedEpoch,
                                welcomeAt: mlsEvent.createdAt, requireChannel: true)
                            try assertOwner()
                            try self.mlsClient.finishLegacyWelcomeActivation(cid: cid, welcome: welcome.data, epoch: joinedEpoch)
                            anchorSaved(nil)
                        } catch { anchorSaved(error) }
                    } else {
                        do {
                            try self.saveMlsGroupJoinedAtAndWait(cidString: cid, epoch: joinedEpoch,
                                welcomeAt: mlsEvent.createdAt, requireChannel: false)
                            anchorSaved(nil)
                        } catch { anchorSaved(error) }
                    }
                case .proposal:
                    throw E2eeSyncApplyError.invalidCommit(reason: "standalone proposal is reserved")
                }

            } catch {
                trace.failure(
                    stage: "protocol_processing_failed",
                    source: "websocket",
                    error: error,
                    protocolType: mlsProtocol.type.rawValue,
                    receipt: self.joinReceiptTraceStatus(for: cid),
                    groupLoaded: self.mlsClient.isGroupLoaded(cid: cid),
                    eventEpoch: mlsProtocol.epoch
                )
                log.error(
                    "[MLS] state=realtime_event_process_failed \(PrivacySafeLogMetadata.errorFields(error))",
                    subsystems: .mls
                )
                self.blockDurableScope(groupCid.rawValue, eventId: mlsEvent.protocolEnvelope?.eventId, error: error)
                if mlsProtocol.type == .commit || mlsProtocol.type == .externalCommit {
                    self.markRealtimeScopeDeferred(groupCid.rawValue, gap: true)
                    self.markScopeNeedsCatchup(groupCid.rawValue)
                    self.scheduleEpochGapSync(
                        cid: groupCid,
                        isForeground: self.isForegroundScope(groupCid.rawValue)
                    )
                }

            }
        }
        // Realtime protocol messages unblock decryption — prioritise them over bulk sync.
        // Chained per channel so commits/welcomes advance the epoch in arrival order and never
        // overtake an in-flight sync op for the same group (see `enqueueGroupOperation`).
        op.queuePriority = .high
        enqueueGroupOperation(op, cidString: groupCid.rawValue)
    }

    private func hasNoPendingMembershipMutation(_ cid: ChannelId) throws -> Bool {
        try mlsClient.membershipMutationStore().load(cid: cid.rawValue) == nil
    }

    private func applyRealtimeCommit(_ event: MLSEvent, scope: ChannelId) throws {
        guard let account = mlsClient.userId, let envelope = event.protocolEnvelope,
              case .protocol(let data) = envelope.event else {
            throw E2eeSyncApplyError.invalidCommit(reason: "canonical realtime Commit envelope missing")
        }
        if data.type == .externalCommit, data.epoch <= 0 {
            return
        }
        guard let targetEpoch = UInt64(exactly: data.epoch), targetEpoch > 0 else {
            throw E2eeSyncApplyError.invalidCommit(reason: "canonical realtime Commit envelope missing")
        }
        guard let generation = UInt64(exactly: data.groupGeneration) else {
            throw E2eeSyncApplyError.invalidCommit(reason: "realtime Commit generation invalid")
        }
        let marker = mlsClient.loadGenerationMarker(cid: scope.rawValue)
        let localGeneration = marker?.generation ?? 0
        if generation < localGeneration { return }
        let group = generation == localGeneration ? try? mlsClient.loadGroup(with: scope.rawValue) : nil
        // Ignore an older notification without making a history/cursor claim or adding work.
        if let group, group.epoch() > targetEpoch { return }
        _ = try durableInboxStore.persistPage(accountId: account, scopeCid: scope.rawValue,
            events: [envelope], hasMore: false, nextCursor: nil)
        // First-login admission and retained candidates already have an owner. Preserve the
        // event while that owner obtains/activates a group; no second join or sync starts here.
        guard generation == localGeneration, group != nil,
              mlsClient.loadPendingGenerationJoin(cid: scope.rawValue) == nil else { return }
        guard generation == 0 || marker?.groupId == data.groupId.map({ Data($0) }) else {
            throw E2eeSyncApplyError.invalidCommit(reason: "realtime Commit generation identity mismatch")
        }
        if let first = try durableInboxStore.loadPendingPrefix(accountId: account, scopeCid: scope.rawValue, limit: 1).first,
           first.eventId != envelope.eventId {
            scheduleDurableDrain(cid: scope, cidString: scope.rawValue)
            return
        }
        let disposition = try processSingleE2eSyncEvent(envelope, accountId: account, cid: scope, cidString: scope.rawValue)
        if case .cursorAdvancedAtomically = disposition {
            // Already finalized atomically via markCommitSuperseded (e.g. companion Welcome Commit).
        } else {
            try durableInboxStore.markRecoveredCommitApplied(accountId: account, scopeCid: scope.rawValue,
                eventId: envelope.eventId)
        }
        syncLock.lock()
        deferredRealtimeScopes.remove(scope.rawValue)
        syncLock.unlock()
        reDecryptPendingMessages(in: scope)
    }

    /// Enqueues a group-state mutation on the shared executor. The existing `Operation` wrapper
    /// is retained at call sites so cancellation and priority behavior stay source-compatible.
    @discardableResult
    private func enqueueGroupOperation(_ op: Operation, cidString: String) -> Operation {
        enqueueGroupOperation(op, cidStrings: [cidString])
    }

    /// Chains one operation behind every listed group and makes future work for each group wait
    /// for it. Removal pages use this barrier because one page may delete several MLS groups but
    /// its single user-scoped cursor cannot advance until every deletion is complete.
    @discardableResult
    private func enqueueGroupOperation(_ op: Operation, cidStrings: Set<String>) -> Operation {
        mutationExecutor.enqueue(scopeIds: cidStrings, priority: op.queuePriority) {
            guard !op.isCancelled else { return }
            op.start()
        }
    }

    func archiveGeneration(for cid: String) throws -> UInt64 {
        try performMlsMutation(cidString: cid) { self.mlsClient.loadGenerationMarker(cid: cid)?.generation ?? 0 }
    }

    func captureHistorySessionOwner() -> () throws -> Void {
        historyPageLock.lock(); let session = historyPageSession; historyPageLock.unlock()
        let user = mlsClient.userId, device = mlsClient.currentDeviceId
        return { [weak self] in
            guard let self, user != nil, self.mlsClient.userId == user, self.mlsClient.currentDeviceId == device else { throw E2eeArchiveError.sessionEnded }
            self.historyPageLock.lock(); let current = self.historyPageSession; self.historyPageLock.unlock()
            guard current == session else { throw E2eeArchiveError.sessionEnded }
        }
    }

    /// Metadata owns this demand. Rendering stays cache-only and never calls bootstrap.
    func requestChannelListPreviews(_ channels: [ChannelPayload]) {
        historyPageLock.lock(); let session = historyPageSession; historyPageLock.unlock()
        let owner = captureHistorySessionOwner()
        guard (try? owner()) != nil else { return }
        historyPageLock.lock()
        guard historyPageSession == session else { historyPageLock.unlock(); return }
        let previews = E2eeChannelListPreview.select(channels,
            retaining: channelListPreviews.values.map { (cid: $0.0, message: $0.1) })
        // Retain only five recent heads across metadata pages; disposable on logout.
        channelListPreviews = Dictionary(uniqueKeysWithValues: previews.map { ($0.cid.rawValue, ($0.cid, $0.message)) })
        historyPageLock.unlock()
        // Membership in this authoritative payload permits an exact archive page.
        // Its independent provider does not depend on the live MLS Ready barrier.
        // A fresh metadata observation may retry a settled partial head; in-flight
        // admission still coalesces the same envelope.
        for preview in previews {
            requestHistoryPage(messages: [preview.message], cid: preview.cid, pageOwner: owner, retry: true, isPreview: true)
        }
    }

    private func restoreChannelListPreviews(scope: String? = nil) {
        let owner = captureHistorySessionOwner()
        historyPageLock.lock()
        let snapshot = Array(channelListPreviews.values)
        historyPageLock.unlock()
        let pending = snapshot.filter { scope == nil || mlsGroupCid(for: $0.0).rawValue == scope }
        for (cid, message) in pending {
            requestHistoryPage(messages: [message], cid: cid, pageOwner: owner, isPreview: true)
        }
    }

    func requestHistoryPage(messages: [MessagePayload], cid: ChannelId, pageOwner: (() throws -> Void)? = nil, retry: Bool = false, isPreview: Bool = false, showHistoryProgress: Bool = false) {
        do { try pageOwner?() } catch { return }
        guard messages.count <= 50 else { return }
        var missing = messages
        var encrypted = false
        var firstEpoch: Int64?
        var committedChannelEpoch: Int64?
        e2eReadContext.performAndWait {
            let channelDTO = ChannelDTO.load(cid: cid, context: e2eReadContext)
            encrypted = channelDTO?.isE2eeEnabled == true
            let effectiveCid = channelDTO.flatMap { try? ChannelId(cid: $0.mlsGroupCid) } ?? cid
            let effectiveDTO = ChannelDTO.load(cid: effectiveCid, context: e2eReadContext)
            firstEpoch = effectiveDTO?.mlsFirstDecryptableEpoch?.int64Value
            if let effectiveDTO, effectiveDTO.mlsFirstDecryptableEpoch != nil, effectiveDTO.mlsEpoch > 0 {
                committedChannelEpoch = Int64(effectiveDTO.mlsEpoch)
            }
            missing = messages.filter { message in
                guard let bytes = message.encryptedData,
                      let row = MessageDTO.load(id: message.id, context: e2eReadContext),
                      row.cid == cid.rawValue, row.encryptedData == Data(bytes),
                      let cached = row.decryptedMessage,
                      cached.ciphertextHash == Data(SHA256.hash(data: Data(bytes))),
                      (try? cached.asPayload()) != nil else { return true }
                return false
            }
        }
        if archiveRecovery == nil, encrypted, !missing.isEmpty, firstEpoch != nil {
            let effectiveCid = mlsGroupCid(for: cid)
            let localGeneration = Int(mlsClient.loadGenerationMarker(cid: effectiveCid.rawValue)?.generation ?? 0)
            let terminalIds: [MessageId] = missing.compactMap { message in
                guard message.encryptedData != nil,
                      message.deletedAt == nil,
                      message.type != .deleted,
                      message.type != .system,
                      let messageEpoch = message.mlsEpoch.map(Int64.init),
                      messageEpoch >= 0 else { return nil }
                guard message.groupGeneration == localGeneration else { return nil }
                if let firstEpoch, messageEpoch < firstEpoch {
                    return message.id
                }
                if let committedChannelEpoch, committedChannelEpoch - messageEpoch > 16 {
                    return message.id
                }
                return nil
            }
            if !terminalIds.isEmpty {
                markMessagesTerminallyUnavailable(terminalIds)
            }
        }
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let page: [E2eeArchiveWire] = missing.compactMap { message in
            guard message.hasAuthoritativeGroupGeneration, message.groupGeneration >= 0,
                  let epoch = message.mlsEpoch, epoch >= 0, let bytes = message.encryptedData, !bytes.isEmpty,
                  let scope = message.historicalScopeCid ?? (cid.type.rawValue == "topic" ? nil : cid.rawValue) else { return nil }
            var raw: [String: E2eeArchiveWire] = ["cid": .string(cid.rawValue), "e2ee_group_id": .string(scope), "message_id": .string(message.id),
                "mls_ciphertext": .bytes(Data(bytes)), "mls_epoch": .uint(UInt64(epoch)), "group_generation": .uint(UInt64(message.groupGeneration)),
                "created_at": .string(formatter.string(from: message.createdAt)), "updated_at": .string(formatter.string(from: message.updatedAt)),
                "user_id": .string(message.user.id), "user": .object(["id": .string(message.user.id)]), "type": .string(message.type.rawValue)]
            if let parent = message.parentId { raw["parent_id"] = .string(parent) }
            if let quote = message.quotedMessageId { raw["quoted_message_id"] = .string(quote) }
            return .object(raw)
        }
        guard !page.isEmpty else { return }
        scheduleHistoryPage(cid: cid, page: page, retry: retry, pageOwner: pageOwner, isPreview: isPreview, showHistoryProgress: showHistoryProgress && encrypted)
    }

    func diagnoseMessageDecryption(_ message: ChatMessage, cid: ChannelId) async -> E2eeMessageInfoReason {
        guard let recovery = archiveRecovery else { return .unavailable }
        guard let cipher = message.encryptedData, !cipher.isEmpty,
              let epoch = message.mlsEpoch, epoch >= 0,
              let generation = message.mlsGroupGeneration, generation >= 0 else { return .invalidEnvelope }
        let assertOwner = captureHistorySessionOwner()
        guard (try? assertOwner()) != nil else { return .unavailable }

        var scope: String?
        var hasPlaintext = false
        e2eReadContext.performAndWait {
            guard let row = MessageDTO.load(id: message.id, context: e2eReadContext),
                  row.cid == cid.rawValue, row.encryptedData == cipher, row.mlsEpoch == Int64(epoch),
                  row.mlsGroupGeneration == Int64(generation), row.updatedAt.bridgeDate == message.updatedAt,
                  row.deletedAt == nil else { return }
            scope = cid.type == .topic ? ChannelDTO.load(cid: cid, context: e2eReadContext)?.mlsGroupCid : cid.rawValue
            if let cached = row.decryptedMessage {
                hasPlaintext = cached.ciphertextHash == Data(SHA256.hash(data: cipher)) && (try? cached.asPayload()) != nil
            }
        }
        guard (try? assertOwner()) != nil else { return .unavailable }
        guard let scope, !scope.isEmpty else { return .invalidEnvelope }
        if hasPlaintext { return .recovered }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var envelope: [String: E2eeArchiveWire] = [
            "cid": .string(cid.rawValue), "e2ee_group_id": .string(scope), "message_id": .string(message.id),
            "mls_ciphertext": .bytes(cipher), "mls_epoch": .uint(UInt64(epoch)), "group_generation": .uint(UInt64(generation)),
            "created_at": .string(formatter.string(from: message.createdAt)),
            "updated_at": .string(formatter.string(from: message.updatedAt)),
            "user_id": .string(message.author.id), "user": .object(["id": .string(message.author.id)]),
            "type": .string(message.type.rawValue)
        ]
        if let parent = message.parentMessageId { envelope["parent_id"] = .string(parent) }
        if let quote = message.quotedMessageId { envelope["quoted_message_id"] = .string(quote) }
        let reason = await recovery.diagnoseHistoryMessage(cid: scope, message: .object(envelope))
        return (try? assertOwner()) != nil ? reason : .unavailable
    }

    func retryRequestedHistoryPage(afterUnlock: Bool = false, for visibleCid: ChannelId? = nil) {
        historyPageLock.lock()
        if afterUnlock { historyPagesInFlight = historyPagesInFlight.filter { $0.value } }
        let requested = lastRequestedHistoryPage; historyPageLock.unlock()
        if let (cid, page, initial) = requested, visibleCid == nil || visibleCid == cid {
            scheduleHistoryPage(cid: cid, page: page, retry: true, showHistoryProgress: visibleCid == nil && initial,
                                rememberPage: visibleCid == nil)
        }
        if afterUnlock { restoreChannelListPreviews() }
    }

    private func scheduleHistoryPage(cid: ChannelId, page: [E2eeArchiveWire], retry: Bool = false, pageOwner: (() throws -> Void)? = nil, isPreview: Bool = false, showHistoryProgress: Bool = false, rememberPage: Bool = true) {
        do { try pageOwner?() } catch { return }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(E2eeArchiveWire.array(page)), encoded.count <= 16 * 1024 * 1024 else { return }
        let key = Data(SHA256.hash(data: encoded)).base64EncodedString()
        historyPageLock.lock()
        if !isPreview, rememberPage { lastRequestedHistoryPage = (cid, page, showHistoryProgress) }
        if retry, historyPagesInFlight[key] == false { historyPagesInFlight.removeValue(forKey: key) }
        let admitted = historyPagesInFlight[key] == nil
        if admitted { historyPagesInFlight[key] = true }
        let requestSession = historyPageSession
        historyPageLock.unlock()
        guard admitted, let recovery = archiveRecovery else {
            if admitted { historyPageLock.lock(); historyPagesInFlight.removeValue(forKey: key); historyPageLock.unlock() }
            return
        }
        let sessionOwner = captureHistorySessionOwner()
        let assertOwner = { try sessionOwner(); try pageOwner?() }
        Task {
            var progress: UUID?
            var skippedInitialPage = false
            defer {
                self.historyPageLock.lock()
                if self.historyPageSession == requestSession {
                    if skippedInitialPage { self.historyPagesInFlight.removeValue(forKey: key) }
                    else { self.historyPagesInFlight[key] = false }
                    if self.historyPagesInFlight.count > 128 {
                        let retired = self.historyPagesInFlight.filter { !$0.value && $0.key != key }.keys
                        for old in retired.prefix(self.historyPagesInFlight.count - 128) { self.historyPagesInFlight.removeValue(forKey: old) }
                    }
                }
                self.historyPageLock.unlock()
                if let progress {
                    self.sessionProgress.endHistoryPage(progress)
                }
            }
            do {
                try assertOwner()
                if showHistoryProgress && !isPreview, await recovery.currentStatus().unlocked {
                    try assertOwner()
                    progress = self.beginHistoryPageProgress(cid: cid, session: requestSession)
                    guard progress != nil else { skippedInitialPage = true; return }
                }
                let grouped = Dictionary(grouping: page) { $0["e2ee_group_id"].string ?? cid.rawValue }
                for (scope, messages) in grouped {
                    try assertOwner()
                    _ = try await recovery.restoreHistoryPage(cid: scope, messages: messages)
                }
            } catch { log.warning("archive_page stage=partial", subsystems: .mls) }
        }
    }

    private func beginHistoryPageProgress(cid: ChannelId, session: UUID) -> UUID? {
        historyPageLock.lock()
        defer { historyPageLock.unlock() }
        guard historyPageSession == session else { return nil }
        return sessionProgress.beginHistoryPage(cid: cid.rawValue)
    }

    func applyArchivedApplication(scopeCid: String, generation: UInt64, archive: Data, snapshot: Data, envelope: E2eeArchiveWire, historicalPage: Bool = false, pageOwner: (() throws -> Void)? = nil) throws {
        guard let messageId = envelope["message_id"].string, let routeCid = envelope["cid"].string ?? Optional(scopeCid),
              let ciphertext = envelope["mls_ciphertext"].bytes, envelope["group_generation"].number ?? 0 == generation,
              routeCid == scopeCid || envelope["parent_cid"].string == scopeCid || envelope["e2ee_group_id"].string == scopeCid else { throw E2eeArchiveError.invalidData }
        let assertOwner = pageOwner ?? captureHistorySessionOwner(); try assertOwner()
        let lockStarted=DispatchTime.now().uptimeNanoseconds
        let work = {
            E2eeArchiveCost.record("lock_wait","success",lockStarted)
            try assertOwner()
            let recovered: MlsArchivedApplicationMessage
            if historicalPage {
                let historical = Provider()
                let decoded = try decryptEpochArchiveV2(provider: historical, archive: archive, snapshot: snapshot,
                    ciphertext: ciphertext, allowOwnMessages: true, maxForwardDistance: 0)
                guard decoded.content.count <= 16 * 1024 * 1024 else { throw E2eeArchiveError.invalidData }
                recovered = MlsArchivedApplicationMessage(plaintext: decoded.content, payload: try JSONDecoder().decode(E2ePayload.self, from: decoded.content),
                    aad: decoded.aad, epoch: decoded.epoch, senderIndex: decoded.senderIndex, senderGeneration: decoded.generation, ownMessage: decoded.ownMessage)
            } else {
                guard UInt64(self.groupGeneration(for: try ChannelId(cid: scopeCid))) == generation else { throw E2eeArchiveError.generationChanged }
                recovered = try self.mlsClient.decryptArchivedApplication(cid: scopeCid, generation: generation,
                    archive: archive, snapshot: snapshot, ciphertext: ciphertext, allowOwnMessages: true)
            }
            guard recovered.epoch == envelope["mls_epoch"].number else { throw E2eeArchiveError.invalidData }
            let members = try JSONDecoder().decode(E2eeArchiveWire.self, from: snapshot)["members"].array
            guard members.contains(where: { $0["leaf_index"].number == UInt64(recovered.senderIndex) && $0["user_id"].string == (envelope["user_id"].string ?? envelope["user"]["id"].string) }) else { throw E2eeArchiveError.invalidData }
            let cid = try ChannelId(cid: routeCid)
            let payload = try E2eeArchiveMessageValidator.validate(recovered.payload, processedAAD: recovered.aad, messageId: messageId,
                cid: cid.rawValue, groupCid: scopeCid, expectedEnvelope: nil)
            var raw = envelope.dictionary
            raw["id"] = .string(messageId)
            raw["cid"] = .string(routeCid)
            if envelope["user"].dictionary.isEmpty, let sender = envelope["user_id"].string { raw["user"] = .object(["id": .string(sender)]) }
            raw["updated_at"] = envelope["updated_at"].string == nil ? envelope["created_at"] : envelope["updated_at"]
            raw["text"] = .string("")
            let message = try JSONDecoder.ermis.decode(MessagePayload.self, from: JSONEncoder().encode(E2eeArchiveWire.object(raw)))
            var published = false
            do {
                try self.database.writeAndWait { session in
                    try assertOwner()
                    guard session.canPublishArchivedCiphertext(messageId: messageId, ciphertext: ciphertext, cid: cid.rawValue) else { return }
                    if let current = session.message(id: messageId) {
                        if current.deletedAt != nil || current.isHardDeleted || current.type == "deleted" { return }
                        if current.encryptedData != ciphertext { return }
                    } else {
                        _ = try session.saveMessage(payload: message, for: cid, syncOwnReactions: false, cache: nil)
                    }
                    try session.saveMessageDecrypt(payload: payload, messageId: messageId, ciphertextHash: Data(SHA256.hash(data: ciphertext)))
                    let current = session.message(id: messageId)
                    current?.text = payload.text
                    current?.forwardCid = payload.authenticatedMetadata?.forwardCid
                    published = true
                }
            } catch { throw E2eeArchiveError.storageFailure }
            try assertOwner()
            guard published else { throw E2eeArchiveError.safeSkipped }
            self.e2eeAttachmentReceiveCoordinator.hydratePreviews(payload: payload, messageId: messageId, cid: cid, source: .scopeSync)
        }
        if historicalPage { try work() } else { try performMlsMutation(cidString: scopeCid, work) }
    }

    private func performMlsMutation<T>(
        cidString: String,
        priority: Operation.QueuePriority = .normal,
        _ mutation: @escaping () throws -> T
    ) throws -> T {
        try mutationExecutor.sync(scopeIds: [cidString], priority: priority, work: mutation)
    }

    private func performMlsMutation<T>(
        cidStrings: Set<String>,
        priority: Operation.QueuePriority = .normal,
        _ mutation: @escaping () throws -> T
    ) throws -> T {
        try mutationExecutor.sync(scopeIds: cidStrings, priority: priority, work: mutation)
    }
    
    private func decryptNewMessageEventIfNeeded(
        message: ChatMessage,
        cid: ChannelId,
        canonicalMessageSequence: UInt64? = nil
    ) {
        log.debug("[MLS] state=realtime_decrypt_started has_epoch=\(message.mlsEpoch != nil)")
        let scope = mlsGroupCid(for: cid)
        guard let encryptedData = message.encryptedData else {
            // Only system messages (which carry no MLS ciphertext) may advance the contiguous
            // `msg_seq` anchor without decryption. Enqueue on the scope's serialized queue so
            // system notices ("A joined", "B left") execute in exact FIFO order behind earlier
            // encrypted messages instead of dropping their seq on the WS thread.
            if message.type == .system, let seq = canonicalMessageSequence {
                let assertOwner = captureRetainedHistoryOwner()
                let op = BlockOperation { [weak self] in
                    guard let self, (try? assertOwner()) != nil else { return }
                    self.observeRealtimeKnownMsgSeq(seq, cid: cid, scope: scope)
                }
                op.queuePriority = .high
                enqueueGroupOperation(op, cidString: scope.rawValue)
            }
            return
        }

        // The sender cannot decrypt its own current-device MLS ciphertext. Its plaintext was
        // durably cached before POST, so the WebSocket echo is only an acknowledgement/update.
        // Skipping only when that cache exists still allows messages from another device of the
        // same user to be decrypted normally.
        if Self.shouldSkipRealtimeDecrypt(
            isSentByCurrentUser: message.isSentByCurrentUser,
            hasCachedPlaintext: message.decryptedMessage != nil
        ) {
            if let seq = canonicalMessageSequence {
                let assertOwner = captureRetainedHistoryOwner()
                let op = BlockOperation { [weak self] in
                    guard let self, (try? assertOwner()) != nil else { return }
                    self.observeRealtimeKnownMsgSeq(seq, cid: cid, scope: scope)
                }
                op.queuePriority = .high
                enqueueGroupOperation(op, cidString: scope.rawValue)
            }
            log.debug(
                "[MLS] state=realtime_decrypt_skipped reason=own_echo_with_cache",
                subsystems: .mls
            )
            if let cached = message.decryptedMessage {
                e2eeAttachmentReceiveCoordinator.hydratePreviews(
                    payload: cached,
                    messageId: message.id,
                    cid: cid,
                    source: .websocket
                )
            }
            return
        }

        let assertOwner = captureRetainedHistoryOwner()
        let scopeRaw = scope.rawValue
        let op = BlockOperation { [weak self] in
            guard let self else { return }
            do {
                try assertOwner()
                try self.receiveStoredRealtimeApplication(
                    messageId: message.id,
                    encryptedData: encryptedData,
                    cid: cid,
                    canonicalMessageSequence: canonicalMessageSequence,
                    assertOwner: assertOwner
                )
            } catch {
                // The intake transaction already retained exact ciphertext. A later Commit or
                // admission retries it locally; cache-only display never owns an offline read.
                log.error("[MLS] state=realtime_decrypt_failed action=retain_ciphertext "
                    + PrivacySafeLogMetadata.errorFields(error), subsystems: .mls)
            }
        }
        op.queuePriority = .high
        enqueueGroupOperation(op, cidString: scopeRaw)
    }

    private func markConnectionLifecycleTransition(state: WebSocketConnectionState? = nil) {
        var shouldCancelFor4003 = false
        syncLock.lock()
        connectionSyncEpoch &+= 1
        postConnectSyncedEpochByScope.removeAll()
        realtimeContiguousMsgSeqByCid.removeAll()
        realtimeObservedCidsByScope.removeAll()
        if let state {
            if state.isConnected {
                wsConnectedDuringCurrentSession = true
            } else {
                if wsConnectedDuringCurrentSession || state != .initialized {
                    wsDisconnectGeneration &+= 1
                }
                wsConnectedDuringCurrentSession = false
                // #12-audit Scenario 2: Any bulk background join in flight when WS disconnects
                // is forbidden from skipping post-join sync and must be marked `needs_catchup = true`.
                if !inFlightBulkJoinScopes.isEmpty {
                    needsCatchupScopes.formUnion(inFlightBulkJoinScopes)
                }
                if case .disconnected(let source) = state,
                   let wsErr = source.serverError?.underlyingError as? WebSocketEngineError,
                   wsErr.code == 4003 {
                    shouldCancelFor4003 = true
                }
            }
        }
        syncLock.unlock()
        realtimeGapGate.reset()
        resetAutoHealState()
        if shouldCancelFor4003 {
            cancelSyncForSessionBoundary(reason: "ws_4003_unauthorized")
        }
    }

    private func resetAutoHealState() {
        syncThrottleQueue.async { [weak self] in
            self?.autoHealWorkItem?.cancel()
            self?.autoHealWorkItem = nil
            self?.autoHealAttempts = 0
            self?.autoHealPendingScopes.removeAll()
        }
    }

    private func collectHealableScopes() -> Set<String> {
        durableApplyLock.lock()
        var candidates = blockedDurableScopes
        durableApplyLock.unlock()

        readinessLock.lock()
        for (cidString, state) in readinessByCid where E2eeSelfHealingPolicy.shouldAutoHealReadiness(state) {
            candidates.insert(cidString)
        }
        let excludedStates: Set<E2eeChannelReadiness> = [
            .manualInterventionRequired,
            .clientUpgradeRequired,
            .degradedNeedsUserRetry
        ]
        candidates = candidates.filter { cidString in
            if let state = readinessByCid[cidString], excludedStates.contains(state) {
                return false
            }
            if resyncCoordinator.isDegradedNeedsUserRetry(cid: cidString),
               mlsClient.loadPendingGenerationJoin(cid: cidString)?.externalJoinBody == nil {
                return false
            }
            return true
        }
        readinessLock.unlock()

        return candidates.filter { cidString in
            if let control = try? installedRecoveryControl(cid: cidString),
               control.control.action == .manualInterventionRequired {
                return false
            }
            return true
        }
    }

    private func scheduleAutoHealIfNeeded(owner: UUID) {
        let scopes = collectHealableScopes()
        syncThrottleQueue.async { [weak self] in
            guard let self, self.sessionProgress.owns(owner) else { return }
            if scopes.isEmpty {
                self.autoHealWorkItem?.cancel()
                self.autoHealWorkItem = nil
                self.autoHealAttempts = 0
                self.autoHealPendingScopes.removeAll()
                return
            }
            self.autoHealPendingScopes.formUnion(scopes)
            let isForegroundTarget = self.activePrioritySyncCid(in: self.autoHealPendingScopes) != nil
            guard self.autoHealWorkItem == nil,
                  let delay = E2eeSelfHealingPolicy.nextAutoHealDelay(
                      attemptsCompleted: self.autoHealAttempts,
                      isForeground: isForegroundTarget
                  ) else {
                return
            }
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.sessionProgress.owns(owner) else { return }
                self.autoHealWorkItem = nil
                let queued = self.autoHealPendingScopes
                self.autoHealPendingScopes.removeAll()
                let liveTargets = queued.intersection(self.collectHealableScopes())
                guard !liveTargets.isEmpty else {
                    self.autoHealAttempts = 0
                    return
                }
                self.autoHealAttempts += 1
                let attempt = self.autoHealAttempts
                let fgNow = self.activePrioritySyncCid(in: liveTargets) != nil
                log.info(
                    "[E2ESyncHealth] auto_heal_probe attempt=\(attempt) scopes=\(liveTargets.count) foreground=\(fgNow)",
                    subsystems: .mls
                )
                let targetChannelIds = liveTargets.compactMap { try? ChannelId(cid: $0) }
                for cid in targetChannelIds {
                    self.scheduleDurableDrain(cid: cid, cidString: cid.rawValue, resetProtocolBlock: true)
                }
                if E2eeSelfHealingPolicy.shouldEscalateAutoHeal(attemptNumber: attempt) {
                    self.recoverRetainedGroups(targetChannelIds) { [weak self] in
                        guard let self, self.sessionProgress.owns(owner) else { return }
                        self.performE2eChannelSync(cids: liveTargets, telemetryTrigger: .periodicPoll) {}
                    }
                } else {
                    self.performE2eChannelSync(cids: liveTargets, telemetryTrigger: .periodicPoll) {}
                }
            }
            self.autoHealWorkItem = item
            self.syncThrottleQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func isRealtimeAwaitingPostConnectSync(_ scopeCid: String) -> Bool {
        syncLock.lock()
        defer { syncLock.unlock() }
        guard connectionSyncEpoch > 0 else { return false }
        return (postConnectSyncedEpochByScope[scopeCid] ?? 0) < connectionSyncEpoch
    }

    private func shouldTriggerPostConnectScopedSync(scopeCid: String) -> Bool {
        let bootstrapCoversScope = bootstrapQueue.hasPendingWorkOrFullSync(
            for: scopeCid,
            inventoryLoading: sessionProgress.isInventoryBootstrapDeferred
        )
        syncLock.lock()
        defer { syncLock.unlock() }
        if bootstrapCoversScope
            || fullSyncQueuedOnThrottle
            || pendingFullSyncAfterCurrent
            || realtimeGapScopes.contains(scopeCid)
            || pendingChannelSyncCids.contains(scopeCid)
            || (isSyncing && !publishedCompletedSyncScopes.contains(scopeCid) && (activeSyncCids.isEmpty || activeSyncCids.contains(scopeCid))) {
            return false
        }
        return true
    }

    private func isRealtimeScopeSyncingOrPending(_ scopeCid: String) -> Bool {
        syncLock.lock()
        defer { syncLock.unlock() }
        return realtimeGapScopes.contains(scopeCid)
            || pendingChannelSyncCids.contains(scopeCid)
            || (isSyncing && !publishedCompletedSyncScopes.contains(scopeCid) && (activeSyncCids.isEmpty || activeSyncCids.contains(scopeCid)))
    }

    private func hasPendingDurableInboxEvents(scopeCid: String) -> Bool {
        guard let accountId = mlsClient.userId else { return false }
        do {
            return !(try durableInboxStore.loadPendingPrefix(accountId: accountId, scopeCid: scopeCid, limit: 1).isEmpty)
        } catch {
            return true
        }
    }

    private func hasRealtimeMsgSeqGap(_ seq: UInt64?, cid: ChannelId) -> Bool {
        guard let seq, seq > 0 else { return false }
        syncLock.lock()
        defer { syncLock.unlock() }
        guard let last = realtimeContiguousMsgSeqByCid[cid.rawValue] else { return false }
        return seq > last + 1
    }

    private func observeRealtimeKnownMsgSeq(_ seq: UInt64?, cid: ChannelId, scope: ChannelId) {
        guard let seq, seq > 0 else { return }
        let drained = realtimeGapGate.observeKnownSeq(
            routeCid: cid.rawValue,
            scopeCid: scope.rawValue,
            seq: seq
        )
        if let contiguous = realtimeGapGate.lastContiguousSeq(for: cid.rawValue) {
            syncLock.lock()
            if let existing = realtimeContiguousMsgSeqByCid[cid.rawValue] {
                if contiguous > existing {
                    realtimeContiguousMsgSeqByCid[cid.rawValue] = contiguous
                }
            } else {
                realtimeContiguousMsgSeqByCid[cid.rawValue] = contiguous
            }
            realtimeObservedCidsByScope[scope.rawValue, default: []].insert(cid.rawValue)
            syncLock.unlock()
        }
        if !drained.isEmpty {
            let assertOwner = captureRetainedHistoryOwner()
            for held in drained {
                let op = BlockOperation { [weak self] in
                    guard let self else { return }
                    do {
                        try assertOwner()
                        try self.receiveStoredRealtimeApplication(
                            messageId: held.messageId,
                            encryptedData: held.encryptedData,
                            cid: held.cid,
                            canonicalMessageSequence: held.seq,
                            assertOwner: assertOwner
                        )
                    } catch {
                        log.error("[MLS] state=realtime_reorder_drain_failed action=retain_ciphertext "
                            + PrivacySafeLogMetadata.errorFields(error), subsystems: .mls)
                    }
                }
                op.queuePriority = .high
                enqueueGroupOperation(op, cidString: scope.rawValue)
            }
        }
    }

    private func recordRealtimeContiguousMsgSeq(_ seq: UInt64?, cid: ChannelId, scope: ChannelId) {
        guard let seq, seq > 0 else { return }
        syncLock.lock()
        if let existing = realtimeContiguousMsgSeqByCid[cid.rawValue] {
            if seq > existing {
                realtimeContiguousMsgSeqByCid[cid.rawValue] = seq
            }
        } else {
            realtimeContiguousMsgSeqByCid[cid.rawValue] = seq
        }
        realtimeObservedCidsByScope[scope.rawValue, default: []].insert(cid.rawValue)
        syncLock.unlock()
        let drained = realtimeGapGate.recordContiguousSeq(
            routeCid: cid.rawValue,
            scopeCid: scope.rawValue,
            seq: seq
        )
        if !drained.isEmpty {
            let assertOwner = captureRetainedHistoryOwner()
            for held in drained {
                let op = BlockOperation { [weak self] in
                    guard let self else { return }
                    do {
                        try assertOwner()
                        try self.receiveStoredRealtimeApplication(
                            messageId: held.messageId,
                            encryptedData: held.encryptedData,
                            cid: held.cid,
                            canonicalMessageSequence: held.seq,
                            assertOwner: assertOwner
                        )
                    } catch {
                        log.error("[MLS] state=realtime_reorder_drain_failed action=retain_ciphertext "
                            + PrivacySafeLogMetadata.errorFields(error), subsystems: .mls)
                    }
                }
                op.queuePriority = .high
                enqueueGroupOperation(op, cidString: scope.rawValue)
            }
        }
    }

    private func rememberDeferredRealtimeMsgSeq(_ seq: UInt64?, messageId: MessageId) {
        guard let seq, seq > 0 else { return }
        syncLock.lock()
        if deferredRealtimeMsgSeqByMessageId.count >= 4096 {
            deferredRealtimeMsgSeqByMessageId.removeAll()
        }
        deferredRealtimeMsgSeqByMessageId[messageId] = seq
        syncLock.unlock()
    }

    @discardableResult
    private func consumeDeferredRealtimeMsgSeq(messageId: MessageId) -> UInt64? {
        syncLock.lock()
        defer { syncLock.unlock() }
        return deferredRealtimeMsgSeqByMessageId.removeValue(forKey: messageId)
    }

    private func markRealtimeScopeDeferred(_ scopeCid: String, gap: Bool = false) {
        syncLock.lock()
        deferredRealtimeScopes.insert(scopeCid)
        if gap {
            realtimeGapScopes.insert(scopeCid)
        }
        syncLock.unlock()
    }

    private func clearRealtimeMsgSeqAnchorsLocked(forScope scopeCid: String) {
        if let cids = realtimeObservedCidsByScope.removeValue(forKey: scopeCid) {
            for rawCid in cids {
                realtimeContiguousMsgSeqByCid.removeValue(forKey: rawCid)
            }
        }
        realtimeContiguousMsgSeqByCid.removeValue(forKey: scopeCid)
    }

    private func clearRealtimeState(forCids cids: Set<String>, scope: String?) {
        durableApplyLock.lock()
        for rawCid in cids {
            acceptedAuthoritativeGenerations.removeValue(forKey: rawCid)
        }
        if let scope {
            acceptedAuthoritativeGenerations.removeValue(forKey: scope)
        }
        durableApplyLock.unlock()
        syncLock.lock()
        for rawCid in cids {
            realtimeContiguousMsgSeqByCid.removeValue(forKey: rawCid)
            deferredRealtimeScopes.remove(rawCid)
            realtimeGapScopes.remove(rawCid)
            realtimeGapRetryAttempts.removeValue(forKey: rawCid)
            sameEpochLkgRescuedEpochByScope.removeValue(forKey: rawCid)
            clearRealtimeMsgSeqAnchorsLocked(forScope: rawCid)
        }
        if let scope {
            deferredRealtimeScopes.remove(scope)
            realtimeGapScopes.remove(scope)
            realtimeGapRetryAttempts.removeValue(forKey: scope)
            sameEpochLkgRescuedEpochByScope.removeValue(forKey: scope)
            clearRealtimeMsgSeqAnchorsLocked(forScope: scope)
        }
        syncLock.unlock()
        for rawCid in cids {
            realtimeGapGate.clearRoute(rawCid)
            realtimeGapGate.clearScope(rawCid)
            database.persistentStoreCoordinator.encryptedMessageStates.clearScope(rawCid)
        }
        if let scope {
            realtimeGapGate.clearScope(scope)
            database.persistentStoreCoordinator.encryptedMessageStates.clearScope(scope)
        }
    }

    private func drainDeferredRealtimeScopeIfReady(_ scopeCid: String) {
        syncLock.lock()
        let hasDeferred = deferredRealtimeScopes.contains(scopeCid)
        let awaitingPostConnectSync = connectionSyncEpoch > 0
            && (postConnectSyncedEpochByScope[scopeCid] ?? 0) < connectionSyncEpoch
        let blockedBySync = awaitingPostConnectSync
            || realtimeGapScopes.contains(scopeCid)
            || pendingChannelSyncCids.contains(scopeCid)
            || (isSyncing && !publishedCompletedSyncScopes.contains(scopeCid) && (activeSyncCids.isEmpty || activeSyncCids.contains(scopeCid)))
        syncLock.unlock()
        guard hasDeferred, !blockedBySync else { return }
        guard !hasPendingDurableInboxEvents(scopeCid: scopeCid) else {
            if let scope = try? ChannelId(cid: scopeCid) {
                scheduleDurableDrain(cid: scope, cidString: scopeCid)
            }
            return
        }
        syncLock.lock()
        let shouldDrain = deferredRealtimeScopes.remove(scopeCid) != nil
        syncLock.unlock()
        guard shouldDrain, let scope = try? ChannelId(cid: scopeCid) else { return }
        syncLock.lock()
        deferredRealtimeScopes.remove(scope.rawValue)
        syncLock.unlock()
        reDecryptPendingMessages(in: scope)
    }

    private func fetchStoredMessageRow(id: MessageId, in context: NSManagedObjectContext) -> MessageDTO? {
        let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
        request.predicate = NSPredicate(format: "id == %@", id)
        request.fetchLimit = 1
        request.returnsObjectsAsFaults = false
        request.includesPendingChanges = false
        return try? context.fetch(request).first
    }

    /// Global WS receive owner, after MessageDTO commit, running on the serialized MLS writer.
    /// Does not manufacture a scope event/cursor or fetch offline history on a cache miss.
    private func receiveStoredRealtimeApplication(
        messageId: MessageId,
        encryptedData: Data,
        cid: ChannelId,
        canonicalMessageSequence: UInt64? = nil,
        assertOwner: () throws -> Void
    ) throws {
        func deferred(_ reason: MlsIncomingTrace.RealtimeDeferral) {
            MlsIncomingTrace.recordRealtimeDeferral(reason, uuid: messageId, ciphertext: encryptedData)
        }
        try assertOwner()
        let scope = mlsGroupCid(for: cid)
        guard !isScopeBlocked(scope.rawValue),
              mlsClient.loadPendingGenerationJoin(cid: scope.rawValue) == nil,
              !mlsClient.hasNonOperationalGroup(cid: scope.rawValue) else {
            deferred(.scopeUnavailable)
            return
        }
        // Never allow live WebSocket application messages to overtake a cold-start/reconnect
        // catch-up, an in-flight scope sync, unapplied durable inbox events, or a detected
        // `msg_seq` gap: advancing OpenMLS's sender ratchet >10 generations
        // (`out_of_order_tolerance`) permanently evicts older message keys.
        if isRealtimeAwaitingPostConnectSync(scope.rawValue) {
            rememberDeferredRealtimeMsgSeq(canonicalMessageSequence, messageId: messageId)
            let needsScopedSync = shouldTriggerPostConnectScopedSync(scopeCid: scope.rawValue)
            markRealtimeScopeDeferred(scope.rawValue, gap: needsScopedSync)
            deferred(.scopeUnavailable)
            if needsScopedSync {
                performE2eChannelSync(cid: scope, telemetryTrigger: .channelGap)
            }
            return
        }
        if isRealtimeScopeSyncingOrPending(scope.rawValue) {
            rememberDeferredRealtimeMsgSeq(canonicalMessageSequence, messageId: messageId)
            markRealtimeScopeDeferred(scope.rawValue)
            deferred(.scopeUnavailable)
            return
        }
        if hasPendingDurableInboxEvents(scopeCid: scope.rawValue) {
            rememberDeferredRealtimeMsgSeq(canonicalMessageSequence, messageId: messageId)
            markRealtimeScopeDeferred(scope.rawValue)
            scheduleDurableDrain(cid: scope, cidString: scope.rawValue)
            deferred(.scopeUnavailable)
            return
        }
        // Layer 1 Defense: Contiguous `msg_seq` Gap Gate + 250ms Reorder Hold + `scope_sync`
        // Escalation. Never advance OpenMLS SenderRatchet on `seq > lastContiguous + 1`.
        let heldItem = canonicalMessageSequence.map {
            HeldRealtimeApplication(messageId: messageId, encryptedData: encryptedData, cid: cid, seq: $0)
        }
        switch realtimeGapGate.evaluateIncoming(
            routeCid: cid.rawValue,
            scopeCid: scope.rawValue,
            seq: canonicalMessageSequence,
            item: heldItem
        ) {
        case .processNow:
            break
        case .holdReorder:
            rememberDeferredRealtimeMsgSeq(canonicalMessageSequence, messageId: messageId)
            deferred(.reorderHold)
            return
        case .escalateSync, .deferLocked:
            rememberDeferredRealtimeMsgSeq(canonicalMessageSequence, messageId: messageId)
            markRealtimeScopeDeferred(scope.rawValue, gap: true)
            deferred(.scopeUnavailable)
            return
        }
        var generation: Int64?, epoch: Int64?, createdAt: Date?
        var rowWasMissing = false
        var rowWasDeleted = false
        var rowCiphertextMismatch = false
        e2eReadContext.performAndWait {
            var row = self.fetchStoredMessageRow(id: messageId, in: self.e2eReadContext)
            if row == nil || row?.encryptedData != encryptedData {
                self.e2eReadContext.refreshAllObjects()
                row = self.fetchStoredMessageRow(id: messageId, in: self.e2eReadContext)
            }
            guard let row else {
                rowWasMissing = true
                return
            }
            if row.deletedAt != nil || row.isHardDeleted || row.type == "deleted" {
                rowWasDeleted = true
                return
            }
            let rowCid = row.cid ?? row.channel?.cid
            guard rowCid == cid.rawValue, row.encryptedData == encryptedData else {
                if rowCid == cid.rawValue {
                    rowCiphertextMismatch = true
                }
                return
            }
            generation = row.mlsGroupGeneration; epoch = row.mlsEpoch; createdAt = row.createdAt.bridgeDate
        }
        guard let generation, let epoch, let createdAt else {
            deferred(.storedMessageMismatch)
            if rowWasMissing || (!rowWasDeleted && rowCiphertextMismatch) {
                rememberDeferredRealtimeMsgSeq(canonicalMessageSequence, messageId: messageId)
                markRealtimeScopeDeferred(scope.rawValue, gap: true)
                performE2eChannelSync(cid: scope, telemetryTrigger: .channelGap)
            }
            return
        }
        guard generation >= 0, UInt64(generation) == (mlsClient.loadGenerationMarker(cid: scope.rawValue)?.generation ?? 0) else {
            rememberDeferredRealtimeMsgSeq(canonicalMessageSequence, messageId: messageId)
            markRealtimeScopeDeferred(scope.rawValue)
            deferred(.generationMismatch)
            return
        }
        guard epoch >= 0, let group = try? mlsClient.loadGroup(with: scope.rawValue), UInt64(epoch) <= group.epoch() else {
            rememberDeferredRealtimeMsgSeq(canonicalMessageSequence, messageId: messageId)
            markRealtimeScopeDeferred(scope.rawValue)
            deferred(.groupEpochUnavailable)
            // #12-audit Scenario 3: Live WS ciphertext arrived at `epoch N+2` while local group
            // is still at `N+1`. Defer decryption and immediately schedule `e2ee_scope_sync` via
            // `UnifiedSyncScheduler` at `P1` (foreground) / `P2` (background) so commit `N+2` is
            // fetched & applied before decrypting.
            if epoch >= 0,
               let group = try? mlsClient.loadGroup(with: scope.rawValue) {
                let isForeground = isForegroundScope(scope.rawValue)
                let jumpAction = PostJoinSyncAuditPolicy.evaluateConcurrentEpochJump(
                    localEpoch: group.epoch(),
                    incomingEpoch: UInt64(epoch),
                    isForeground: isForeground
                )
                if jumpAction.shouldScheduleSync {
                    markScopeNeedsCatchup(scope.rawValue)
                    scheduleEpochGapSync(cid: scope, isForeground: isForeground)
                }
            }
            return
        }
        if let firstEpoch = firstDecryptableEpoch(for: scope), epoch < firstEpoch {
            deferred(.beforeFirstEpoch)
            return
        }
        if let account = mlsClient.userId,
           let boundary = try durableInboxStore.localJoinBoundary(accountId: account, scopeCid: scope.rawValue),
           createdAt < boundary.createdAt {
            deferred(.beforeJoinBoundary)
            return
        }
        guard !hasLocalJoinReceipt(for: scope.rawValue) else {
            deferred(.joinReceipt)
            return
        }
        try assertOwner()
        // The plaintext-first native receive helper also closes a crash between decoded DB
        // persistence and provider save. A display cache alone must not skip that proof step.
        _ = try decryptMessagePayloadSyncThrowing(messageId: messageId, encryptedData: encryptedData,
            cid: cid, receiveSource: .websocket)
        try assertOwner()
        let resolvedSeq = canonicalMessageSequence ?? consumeDeferredRealtimeMsgSeq(messageId: messageId)
        recordRealtimeContiguousMsgSeq(resolvedSeq, cid: cid, scope: scope)
    }

    static func shouldSkipRealtimeDecrypt(
        isSentByCurrentUser: Bool,
        hasCachedPlaintext: Bool
    ) -> Bool {
        isSentByCurrentUser && hasCachedPlaintext
    }
    
    private func decryptUpdatedMessageEventIfNeeded(message: ChatMessage, cid: ChannelId) {
        // Another device of the same account can edit this message. The only own echo
        // we may skip is one with plaintext bound to this exact canonical ciphertext.
        // Reuse the normal ordered scope gate; never consume the ratchet on the UI path.
        decryptNewMessageEventIfNeeded(message: message, cid: cid)
    }

    /// Re-decrypts a message after a `message.updated` event WITHOUT discarding the existing
    /// decrypted cache up front.
    ///
    /// An MLS application message can only be decrypted once — the ratchet secret is deleted on
    /// first use (forward secrecy). A `message.updated` event, however, does NOT always carry new
    /// ciphertext: reactions, pins, read receipts and plain re-deliveries (over WebSocket *and*
    /// the E2E sync) all re-emit the message with its *original*, already-consumed ciphertext.
    /// The previous implementation deleted the decrypted cache and re-decrypted that unchanged
    /// ciphertext, which is guaranteed to fail — flipping an already-readable message back to the
    /// "Message is encrypted" placeholder. This is the "see the message, then it changes to
    /// undecrypted" report.
    ///
    /// Strategy: attempt a fresh MLS decrypt that bypasses the cache; overwrite the cache only on
    /// success (a genuine edit produces new, decryptable ciphertext). On failure, leave the
    /// existing cache untouched so the message keeps showing its decrypted content.
    /// Must run on `MlsMutationExecutor`.
    private func reDecryptUpdatedMessageSync(
        messageId: MessageId,
        encryptedData: Data,
        cid: ChannelId,
        receiveSource: E2eeAttachmentReceiveSource,
        expectedEnvelope: E2eeReceivedMessageEnvelope? = nil
    ) throws {
        if let cached = try boundDisplayPayload(messageId: messageId, encryptedData: encryptedData,
                                               expectedEnvelope: expectedEnvelope) {
            e2eeAttachmentReceiveCoordinator.hydratePreviews(payload: cached, messageId: messageId,
                cid: cid, source: receiveSource)
            return
        }
        if let own = try acceptedOwnCaptionEditPayload(messageId: messageId, ciphertext: encryptedData,
                                                       cid: cid, expectedEnvelope: expectedEnvelope) {
            try database.writeAndWait { session in
                try session.saveMessageDecrypt(payload: own, messageId: messageId,
                    ciphertextHash: Data(SHA256.hash(data: encryptedData)))
                session.message(id: messageId)?.text = own.text
            }
            e2eeAttachmentReceiveCoordinator.hydratePreviews(payload: own, messageId: messageId,
                cid: cid, source: receiveSource)
            return
        }
        _ = try decryptMessagePayloadSyncThrowing(messageId: messageId, encryptedData: encryptedData,
            cid: cid, receiveSource: receiveSource, expectedEnvelope: expectedEnvelope)
    }

    private func acceptedOwnCaptionEditPayload(messageId: MessageId, ciphertext: Data, cid: ChannelId,
        expectedEnvelope: E2eeReceivedMessageEnvelope?) throws -> E2ePayload? {
        let owner = try mlsClient.sendIntentOwner(), fence = try captureSendOwnerFence()
        guard let intent = try mlsClient.captionEditIntentStore().acceptedEdit(owner: owner,
                messageId: messageId, ciphertext: ciphertext) else { return nil }
        try fence()
        guard intent.cid == mlsGroupCid(for: cid).rawValue,
              intent.generation == UInt64(groupGeneration(for: cid)), intent.nativeSealed else {
            throw MlsSendIntentError.conflict
        }
        let binding = try mlsClient.applicationSendBinding(cid: intent.cid)
        guard binding.0 == intent.generation, binding.1 == intent.groupId, binding.2 == intent.providerId else {
            throw MlsSendIntentError.conflict
        }
        try fence()
        return try validatedPayload(JSONDecoder().decode(E2ePayload.self, from: intent.payload),
            processedAAD: intent.aad, messageId: messageId, cid: cid, expectedEnvelope: expectedEnvelope)
    }

    /// Enqueues `reDecryptUpdatedMessageSync` on `MlsMutationExecutor`. Used by the WebSocket
    /// `message.updated` path, which is not already running on the executor.
    private func reDecryptUpdatedMessage(
        messageId: MessageId,
        encryptedData: Data,
        cid: ChannelId,
        receiveSource: E2eeAttachmentReceiveSource
    ) {
        let op = BlockOperation { [weak self] in
            try? self?.reDecryptUpdatedMessageSync(
                messageId: messageId,
                encryptedData: encryptedData,
                cid: cid,
                receiveSource: receiveSource
            )
        }
        op.queuePriority = .high
        enqueueGroupOperation(op, cidString: mlsGroupCid(for: cid).rawValue)
    }

    /// Persists plaintext first and only then advances the OpenMLS receiver ratchet on disk.
    /// The two stores cannot share a transaction; replay recovery distinguishes a stale provider
    /// from an already-saved provider through `MlsError.MessageAlreadyConsumed`.
    @discardableResult
    private func persistProcessedApplicationMessage(
        _ processed: MlsProcessedApplicationMessage,
        messageId: MessageId,
        encryptedData: Data,
        cid: ChannelId,
        group: Group,
        receiveSource: E2eeAttachmentReceiveSource,
        expectedEnvelope: E2eeReceivedMessageEnvelope? = nil,
        incomingUpdatedAt: Date? = nil
    ) throws -> E2ePayload {
        let authenticatedPayload = try validatedPayload(
            processed.payload,
            processedAAD: processed.aad,
            messageId: messageId,
            cid: cid,
            expectedEnvelope: expectedEnvelope
        )
        let ciphertextHash = Data(SHA256.hash(data: encryptedData))
        var supersededByNewerCiphertext = false
        try database.writeAndWait { session in
            if receiveSource == .scopeSync,
               let incomingUpdatedAt,
               let message = session.message(id: messageId),
               message.deletedAt == nil, !message.isHardDeleted, message.type != "deleted",
               let existingCipher = message.encryptedData,
               existingCipher != encryptedData,
               incomingUpdatedAt > message.updatedAt.bridgeDate {
                // Bellboy `/v1/e2ee/scope_sync` returns the mutated-in-place `messages`-table row
                // carrying the newer edited ciphertext (`updated_at > message.updatedAt`). Promote
                // `MessageDTO.encryptedData` before `saveMessageDecrypt` so we cache the decrypted
                // edited plaintext instead of discarding it after OpenMLS consumed its ratchet key.
                message.encryptedData = encryptedData
                message.updatedAt = incomingUpdatedAt.bridgeDate
            }
            do {
                let savedDecrypt = try session.saveMessageDecrypt(
                    payload: authenticatedPayload,
                    messageId: messageId,
                    ciphertextHash: ciphertextHash
                )
                if let message = session.message(id: messageId) {
                    if message.encryptedData == nil {
                        message.encryptedData = encryptedData
                    }
                    if message.decryptedMessage == nil {
                        message.decryptedMessage = savedDecrypt
                    }
                    message.text = authenticatedPayload.text
                    message.forwardCid = authenticatedPayload.authenticatedMetadata?.forwardCid
                }
            } catch E2eCachedAttachmentsError.staleCiphertext where receiveSource == .scopeSync {
                // MessageDTO already holds a newer edited ciphertext (e.g. from REST query) or was
                // deleted. Preserve the newer MessageDTO while still committing the OpenMLS ratchet
                // advance so the subsequent `message_updated` / `message_deleted` event can apply.
                supersededByNewerCiphertext = true
            }
        }
        log.info("[MLS] application_checkpoint stage=decoded_committed result=stored", subsystems: .mls)
        if !supersededByNewerCiphertext {
            MlsIncomingTrace.record(.decodedCacheSaved, uuid: messageId, ciphertext: encryptedData)
            let diagnosticHash = ciphertextHash.map { String(format: "%02x", $0) }.joined()
            log.info("mls_application_readback uuid=\(messageId.lowercased()) cipher_sha256=\(diagnosticHash) result=committed", subsystems: .mls)
        }
        let scope = mlsGroupCid(for: cid)
        let checkpointCaptured = mlsClient.captureReceiveCheckpoint(cid: scope.rawValue, group: group)
        do {
            try mlsClient.saveState(of: group)
            if checkpointCaptured {
                mlsClient.commitReceiveCheckpoint(cid: scope.rawValue)
            }
        } catch {
            if checkpointCaptured {
                let rolledBack = mlsClient.rollbackReceiveCheckpointIfSafe(cid: scope.rawValue, group: group)
                log.warning(
                    "[MLS] stage=single_receive_checkpoint_rollback scope=\(scope.rawValue) rolled_back=\(rolledBack)",
                    subsystems: .mls
                )
            }
            throw error
        }
        log.info("[MLS] application_checkpoint stage=provider_saved result=stored", subsystems: .mls)
        if !supersededByNewerCiphertext {
            e2eeAttachmentReceiveCoordinator.hydratePreviews(
                payload: authenticatedPayload,
                messageId: messageId,
                cid: cid,
                source: receiveSource
            )
        }
        return authenticatedPayload
    }

    private func validatedPayload(
        _ payload: E2ePayload, processedAAD: Data, messageId: MessageId, cid: ChannelId,
        expectedEnvelope: E2eeReceivedMessageEnvelope?
    ) throws -> E2ePayload {
        try E2eeArchiveMessageValidator.validate(payload, processedAAD: processedAAD, messageId: messageId,
            cid: cid.rawValue, groupCid: mlsGroupCid(for: cid).rawValue, expectedEnvelope: expectedEnvelope)
    }

    private func handleHealthCheckEvent(_ event: HealthCheckEvent) {
        // Health checks are periodic liveness signals. Full catch-up is triggered only by the
        // connection-state transition above; doing it here polls scope_sync on every pong.
        // The health payload is only a bounded wake-up hint. Inventory authority and the durable
        // demand generation come from GET /v1/e2ee/key_packages/count, matching Android.
        guard let remaining = event.keyPackagesRemaining,
              let target = event.keyPackageRefillTarget,
              let lowWatermark = event.keyPackageRefillLowWatermark,
              E2eeKeyPackageRefillPolicy.shouldReconcileHealthCheck(
                remaining: remaining,
                target: target,
                lowWatermark: lowWatermark
              )
        else {
            return
        }
        reconcileKeyPackageInventory(reason: "manual", trigger: "health")
    }

    private func reconcileKeyPackageInventory(reason: String, trigger: String) {
        guard let token = beginKeyPackageRefill() else { return }
        log.info("keypackage_refill phase=started trigger=\(trigger)", subsystems: .mls)
        let user = mlsClient.userId, device = mlsClient.currentDeviceId, origin = apiClient.encoder.baseURL
        // Preflight can fail before a private snapshot exists. Retry only for this same
        // semantic session; a later successful attempt still acquires the full owner fence.
        let sessionCurrent: () throws -> Void = { [weak self] in
            guard let self, self.mlsClient.userId == user, self.mlsClient.currentDeviceId == device,
                self.apiClient.encoder.baseURL == origin,
                self.keyPackageRefillStateQueue.sync(execute: { self.keyPackageRefillToken == token })
            else { throw ClientError.Unexpected("key_package_scope_changed") }
        }
        do {
            let snapshot = try performMlsMutation(cidString: "__identity__") { () -> (String, String, Identity, Provider, MlsKeyPackageWorkStore) in
                guard let user = self.mlsClient.userId, let device = self.mlsClient.currentDeviceId,
                    let identity = self.mlsClient.identity, let provider = self.mlsClient.provider else { throw ClientError.MlsNoIdentityError() }
                return (user, device, identity, provider, try self.mlsClient.keyPackageWorkStore(origin: self.apiClient.encoder.baseURL.absoluteString))
            }
            let current: () throws -> Void = { [weak self] in
                guard let self, self.mlsClient.userId == snapshot.0, self.mlsClient.currentDeviceId == snapshot.1,
                    self.mlsClient.identity === snapshot.2, self.mlsClient.provider === snapshot.3,
                    self.apiClient.encoder.baseURL == origin,
                    self.keyPackageRefillStateQueue.sync(execute: { self.keyPackageRefillToken == token }) else { throw ClientError.Unexpected("key_package_scope_changed") }
            }
            let pipeline = try MlsKeyPackagePipeline(api: apiClient, store: snapshot.4, assertOwner: current,
                probe: { [weak self] refs in
                    guard let self else { throw ClientError.MlsNoProviderError() }
                    return try self.performMlsMutation(cidString: "__identity__") { try current(); return try self.mlsClient.probeKeyPackageOwnership(refs) }
                }, providerId: { [weak self] in
                    guard let self else { throw ClientError.MlsNoProviderError() }
                    return try self.performMlsMutation(cidString: "__identity__") { try current(); return try self.mlsClient.keyPackageUploadProviderId() }
                }, generate: { [weak self] id, nativeProviderId, count in
                    guard let self else { throw ClientError.MlsNoProviderError() }
                    return try self.performMlsMutation(cidString: "__identity__") { try current(); return try self.mlsClient.prepareKeyPackageUpload(id: id, scope: snapshot.4.scope, nativeProviderId: nativeProviderId, count: count) }
                }, recover: { [weak self] id in
                    guard let self else { throw ClientError.MlsNoProviderError() }
                    return try self.performMlsMutation(cidString: "__identity__") { try current(); return try self.mlsClient.recoverKeyPackageUpload(id: id, scope: snapshot.4.scope) }
                }, completion: { [weak self] at in
                    self?.completeKeyPackageRefill(token: token, at: at, reason: reason, assertOwner: current)
                })
            keyPackageRefillStateQueue.sync { keyPackagePipeline = pipeline }
            pipeline.start(reason: reason)
        } catch {
            completeKeyPackageRefill(token: token, at: Date().timeIntervalSince1970 + 30,
                reason: reason, assertOwner: sessionCurrent)
            log.warning("[MLS] state=keypackage_refill_pending reason=private_or_storage_uncertain", subsystems: .mls)
        }
    }

    private func beginKeyPackageRefill() -> UUID? {
        keyPackageRefillStateQueue.sync {
            guard keyPackageRefillSchedule.begin(at: ProcessInfo.processInfo.systemUptime) else { return nil }
            keyPackageWake?.cancel()
            keyPackageWake = nil
            let token = UUID()
            keyPackageRefillToken = token
            return token
        }
    }

    private func completeKeyPackageRefill(token: UUID, at: TimeInterval, reason: String, assertOwner: @escaping () throws -> Void) {
        keyPackageRefillStateQueue.async {
            guard self.keyPackageRefillToken == token else { return }
            let uptime = ProcessInfo.processInfo.systemUptime
            self.keyPackageRefillSchedule.complete(at: uptime)
            self.keyPackagePipeline = nil
            self.keyPackageWake?.cancel()
            let delay = self.keyPackageRefillSchedule.wakeDelay(requestedAt: at,
                wallTime: Date().timeIntervalSince1970, uptime: uptime)
            let wake = DispatchWorkItem { [weak self] in
                do { try assertOwner(); self?.reconcileKeyPackageInventory(reason: reason, trigger: "continuation") } catch { }
            }
            self.keyPackageWake = wake
            log.info("keypackage_refill phase=deferred delay_ms=\(Int(delay * 1000))", subsystems: .mls)
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: wake)
        }
    }
    
    func hashChannelId(projectId: String, userIds: [String]) -> ChannelId {
        let cidString = mlsClient.getChannelId(projectId: projectId, userIds: userIds)
        return ChannelId(type: .messaging, id: cidString)
    }
    
    // MARK: - E2EE Sync
    
    /// Resolves the sync cursor (milliseconds since epoch) for a single channel.
    ///
    /// The resolution order is:
    /// 1. Durable fetch cursor from Core Data.
    /// 2. Legacy cursor in UserDefaults during migration.
    /// 3. MLS join/member/login boundary for a first sync.
    ///
    /// Returns `nil` when no cursor can be determined (e.g. the device hasn't joined the MLS group yet).
    private func resolveSyncCursor(cidString: String, mlsJoinedAt: NSDate?, memberCreatedAt: NSDate?, deviceLoginTime: Date?) -> ScopeSyncCursorPayload? {
        var pendingJoinReceipt = false
        var joinProof: E2eeDurableInboxStore.LocalJoinReceiptProof?
        syncLock.lock()
        let activeRewindCursor: ScopeSyncCursorPayload? = needsCatchupScopes.contains(cidString)
            ? postJoinRewindCursors[cidString]
            : nil
        syncLock.unlock()
        let membershipBoundCursor: ScopeSyncCursorPayload? = memberCreatedAt.map {
            Self.cursor(fromMilliseconds: Int64($0.timeIntervalSince1970 * 1000))
        }
        if let accountId = mlsClient.userId {
            do {
                if let durableCursor = try durableInboxStore.fetchCursor(
                    accountId: accountId,
                    scopeCid: cidString
                ) {
                    if let rewind = activeRewindCursor, durableCursor.isStrictlyAfter(rewind) {
                        if let bound = membershipBoundCursor, bound.isStrictlyAfter(rewind) {
                            return bound
                        }
                        return rewind
                    }
                    return durableCursor
                }
                joinProof = try durableInboxStore.localJoinReceiptProof(
                    accountId: accountId, scopeCid: cidString
                )
                pendingJoinReceipt = joinProof != nil
            } catch {
                log.error(
                    "[E2eSync] state=fetch_cursor_read_failed \(PrivacySafeLogMetadata.errorFields(error))",
                    subsystems: .mls
                )
                return nil
            }
        }
        if let rewind = activeRewindCursor {
            if let bound = membershipBoundCursor, bound.isStrictlyAfter(rewind) {
                return bound
            }
            return rewind
        }

        // Legacy migration fallback. Once a durable cursor exists it is authoritative.
        if let savedCursor = e2eSyncCursor(for: cidString) {
            if let memberCreatedAt,
               let savedDate = Self.parseRemovedAt(savedCursor.createdAt),
               memberCreatedAt.timeIntervalSince1970 > savedDate.timeIntervalSince1970 {
                // Kicked then re-added: membership is newer than the saved cursor. Drop the
                // stale local group and restart from the new membership boundary.
                if (try? mlsClient.loadGroup(with: cidString)) != nil {
                    do {
                        try performMlsMutation(cidString: cidString) {
                            try self.mlsClient.deleteGroup(cid: cidString)
                        }
                    } catch {
                        log.error(
                            "[MLS] state=group_delete_failed reason=user_removed "
                                + PrivacySafeLogMetadata.errorFields(error),
                            subsystems: .mls
                        )
                    }
                }
                return Self.cursor(fromMilliseconds: Int64(memberCreatedAt.timeIntervalSince1970 * 1000))
            }
            return savedCursor
        }
        // An optional canonical receipt anchor selects the FIRST fetch only.
        // It never advances a durable cursor or authorizes protocol application.
        if let proof = joinProof, proof.status == .merged,
           let owner = bootstrapOwnerStamp(),
           let bytes = try? mlsClient.readRecoveryCheckpoint(key: initialJoinSyncKey(cidString, owner: owner)),
           let hint = try? JSONDecoder.default.decode(InitialJoinSyncAnchor.self, from: bytes),
           hint.owner == owner, hint.cid == cidString, hint.commitHash == proof.commitHash,
           hint.epoch == proof.epoch, hint.deviceId == proof.requestDeviceId,
           hint.deviceId == mlsClient.currentDeviceId,
           hint.marker == mlsClient.loadGenerationMarker(cid: cidString),
           hint.cursor.eventId == Self.zeroEventId,
           let parsed = ScopeSyncCursorPayload.parseRFC3339Timestamp(hint.cursor.createdAt),
           parsed.seconds > 0,
           UInt64(parsed.seconds) <= ScopeSyncCursorPayload.maxValidRFC3339EpochSeconds {
            return hint.cursor
        }
        // A locally merged join still needs its exact canonical commit boundary.
        // The device join timestamp is written AFTER acceptance and can skip that
        // commit on a first sync. Use the already-authoritative membership anchor
        // only while that receipt remains; never rewind a durable/legacy cursor.
        if pendingJoinReceipt, let memberCreatedAt {
            return Self.cursor(fromMilliseconds: Int64(memberCreatedAt.timeIntervalSince1970 * 1000))
        }
        if let anchor = mlsJoinedAt {
            // A Welcome records its server time. Start with the zero UUID so other
            // events in its timestamp bucket are not skipped by an exclusive cursor.
            return Self.cursor(fromMilliseconds: Int64(anchor.timeIntervalSince1970 * 1000))
        }
        // 3. If the user joined on another device after this device logged in, use loginTime.
        if let loginTime = deviceLoginTime,
           let memberCreatedAt = memberCreatedAt as? Date,
           memberCreatedAt > loginTime {
            return Self.cursor(fromMilliseconds: Int64(loginTime.timeIntervalSince1970 * 1000))
        }

        if let memberCreatedAt {
            return Self.cursor(fromMilliseconds: Int64(memberCreatedAt.timeIntervalSince1970 * 1000))
        }
        return nil
    }
    
    /// Throttled entry point. Runs the leading call right away and coalesces a burst of
    /// follow-up triggers (pagination pages, repeated foreground/reconnect resyncs) into a
    /// single trailing run, instead of starting a full sync per trigger.
    func performE2eSync(trigger: String = "explicit", telemetryTrigger: SyncTelemetryTrigger? = nil) {
        let canonicalTrigger = telemetryTrigger ?? resolveCanonicalSyncTrigger(for: trigger)
        let syncKind = SyncStartupTelemetry.classifySyncKind(for: .e2eSync) ?? .globalSync
        if bootstrapQueue.deferFullSyncIfAdmitted(inventoryLoading: sessionProgress.isInventoryBootstrapDeferred) {
            syncStartupTelemetry?.recordCoalescedSyncCall(
                syncKind: syncKind,
                trigger: canonicalTrigger,
                scopeCount: 0,
                scopeKey: "empty",
                coalescedCount: 1,
                matchAnyInFlightOfSameKind: true
            )
            return
        }
        reconcilePendingGroupInfoRepairs()
        let owner = sessionProgress.owner

        if unifiedSyncSchedulerEnabled {
            syncLock.lock()
            let hasPriorDisconnect = wsDisconnectGeneration > 0
            syncLock.unlock()
            let isReconnectStormTrigger = (telemetryTrigger == .websocketReconnect)
                || (trigger == "connection_established" && hasPriorDisconnect)
            if isReconnectStormTrigger {
                let scheduler = unifiedSyncScheduler
                Task { [weak self] in
                    guard let self, self.sessionProgress.owns(owner) else { return }
                    do {
                        let outcome = try await scheduler.scheduleReconnectSync(
                            syncKind: syncKind,
                            scopes: [],
                            cursorKey: "reconnect_wave"
                        ) { _ in
                            SyncExecutionResult(returnedEvents: 0, httpStatus: nil)
                        }
                        guard self.sessionProgress.owns(owner) else { return }
                        if outcome.wasCoalesced {
                            self.syncStartupTelemetry?.recordCoalescedSyncCall(
                                syncKind: syncKind,
                                trigger: .websocketReconnect,
                                scopeCount: 0,
                                scopeKey: "empty",
                                coalescedCount: 1,
                                matchAnyInFlightOfSameKind: true
                            )
                            return
                        }
                        self.performE2eSyncNow(
                            trigger: trigger,
                            telemetryTrigger: .websocketReconnect,
                            clearThrottleQueueFlag: true
                        )
                    } catch {
                        // Cancelled on session epoch advance (logout / disconnect / account switch / WS 4003).
                    }
                }
                return
            }
            let queuedAtMs = syncStartupTelemetry?.nowMs()
            syncLock.lock()
            fullSyncQueuedOnThrottle = true
            if throttleQueuedAtMs == nil {
                throttleQueuedAtMs = queuedAtMs
            }
            syncLock.unlock()
            self.performE2eSyncNow(
                trigger: trigger,
                telemetryTrigger: canonicalTrigger,
                clearThrottleQueueFlag: true
            )
            return
        }

        let queuedAtMs = syncStartupTelemetry?.nowMs()
        syncLock.lock()
        fullSyncQueuedOnThrottle = true
        if throttleQueuedAtMs == nil {
            throttleQueuedAtMs = queuedAtMs
        }
        syncLock.unlock()
        syncThrottleQueue.async { [weak self] in
            guard let self, self.sessionProgress.owns(owner) else { return }
            let now = Date()
            if let last = self.lastSyncTriggeredAt {
                let elapsed = now.timeIntervalSince(last)
                if elapsed < self.syncThrottleInterval {
                    // Within the throttle window — schedule one trailing run (coalesce).
                    self.syncLock.lock()
                    self.throttleCoalescedCount += 1
                    self.syncLock.unlock()
                    self.syncStartupTelemetry?.recordCoalescedSyncCall(
                        syncKind: syncKind,
                        trigger: canonicalTrigger,
                        scopeCount: 0,
                        scopeKey: "empty",
                        coalescedCount: 1,
                        matchAnyInFlightOfSameKind: true
                    )
                    guard self.pendingSyncWorkItem == nil else { return }
                    let item = DispatchWorkItem { [weak self] in
                        guard let self, self.sessionProgress.owns(owner) else { return }
                        self.pendingSyncWorkItem = nil
                        self.lastSyncTriggeredAt = Date()
                        self.performE2eSyncNow(
                            trigger: trigger,
                            telemetryTrigger: canonicalTrigger,
                            clearThrottleQueueFlag: true
                        )
                    }
                    self.pendingSyncWorkItem = item
                    self.syncThrottleQueue.asyncAfter(
                        deadline: .now() + (self.syncThrottleInterval - elapsed),
                        execute: item
                    )
                    return
                }
            }
            self.lastSyncTriggeredAt = now
            self.performE2eSyncNow(
                trigger: trigger,
                telemetryTrigger: canonicalTrigger,
                clearThrottleQueueFlag: true
            )
        }
    }

    /// Fetches all missed E2EE events for every MLS-enabled channel since the last known cursor,
    /// applying protocol messages and decrypting application messages in order.
    private func performE2eSyncNow(
        trigger: String,
        telemetryTrigger: SyncTelemetryTrigger? = nil,
        completion: (() -> Void)? = nil,
        clearThrottleQueueFlag: Bool = false
    ) {
        let canonicalTrigger = telemetryTrigger ?? resolveCanonicalSyncTrigger(for: trigger)
        let syncKind = SyncStartupTelemetry.classifySyncKind(for: .e2eSync) ?? .globalSync
        syncLock.lock()
        if clearThrottleQueueFlag {
            fullSyncQueuedOnThrottle = false
        }
        guard !isSyncing else {
            pendingFullSyncAfterCurrent = true
            if pendingFullSyncTrigger == nil {
                pendingFullSyncTrigger = canonicalTrigger
            }
            pendingFullSyncCoalescedCount += 1
            let activeScopeSnapshot = activeSyncCids
            if let completion { pendingSyncCompletions.append(completion) }
            syncLock.unlock()
            syncStartupTelemetry?.recordCoalescedSyncCall(
                syncKind: syncKind,
                trigger: canonicalTrigger,
                scopeCount: activeScopeSnapshot.count,
                scopeKey: SyncStartupTelemetry.scopeKey(for: activeScopeSnapshot),
                coalescedCount: 1,
                matchAnyInFlightOfSameKind: true
            )
            log.debug("[E2eSync] mode=full state=coalesced trigger=\(trigger)", subsystems: .mls)
            return
        }
        isSyncing = true
        pendingFullSyncAfterCurrent = false
        activeSyncTrigger = canonicalTrigger
        activeSyncCoalescedCount = throttleCoalescedCount
        throttleCoalescedCount = 0
        activeSyncEnqueuedAtMs = throttleQueuedAtMs ?? syncStartupTelemetry?.nowMs()
        throttleQueuedAtMs = nil
        syncProgressTicket = sessionProgress.begin("preparing")
        syncIncludesStandard = true
        standardSyncFinishing = false
        if let completion { activeSyncCompletions.append(completion) }
        syncLock.unlock()
        resumeOutgoingRetirements()
        resumeOutgoingReconciliation?()
        auditRetainedMembershipIfRequested()
        
        var cursors: [String: ScopeSyncCursorPayload] = [:]
        var membershipDates: [String: Date] = [:]
        let deviceLoginTime = loginTime
        // Resolve cursors on a background context — this scans all MLS channels (and may touch
        // MLS storage in `resolveSyncCursor`), which must not run on the main thread.
        let context = database.backgroundReadOnlyContext
        var candidateCids = Set<String>()
        context.performAndWait { candidateCids = Set(ChannelDTO.fetchAllJoinedMlsEnabled(context: context).map(\.cid)) }
        let scopes = Set(candidateCids.compactMap { try? ChannelId(cid: $0) }.map { mlsGroupCid(for: $0).rawValue })
        prepareLiveScopes(scopes) { [weak self] allowed in
        guard let self else { return }
        context.performAndWait {
            let channels = ChannelDTO.fetchAllJoinedMlsEnabled(context: context)
            for ch in channels where allowed.contains(ch.cid) {
                if let cursor = self.resolveSyncCursor(
                    cidString: ch.cid,
                    mlsJoinedAt: ch.mlsGroupJoinedAt,
                    memberCreatedAt: ch.membership?.memberCreatedAt,
                    deviceLoginTime: deviceLoginTime
                ) {
                    cursors[ch.mlsGroupCid] = cursor
                    membershipDates[ch.mlsGroupCid] = ch.membership?.memberCreatedAt?.bridgeDate
                }
            }
        }
        guard !cursors.isEmpty else {
            self.finishSync()
            return
        }
        self.syncLock.lock()
        self.activeSyncCids = Set(cursors.keys)
        self.activeSyncMembershipDates = membershipDates
        self.unverifiedLiveSyncScopes.formUnion(cursors.keys)
        self.successfulSyncScopes.removeAll()
        self.publishedCompletedSyncScopes.removeAll()
        self.deferredSyncCursors.removeAll()
        self.successfulSyncConnectionEpochs.removeAll()
        self.pendingSyncReadinessScopes.removeAll()
        self.syncLock.unlock()
        log.debug(
            "[E2eSync] mode=full state=started trigger=\(trigger) scope_count=\(cursors.count)",
            subsystems: .mls
        )
        self.replayDurablePendingEvents(scopeCids: Set(cursors.keys))
        self.startSyncPages(cursors: cursors)
        }
    }
    
    /// Called after a channel list API response is saved to the database.
    /// For each MLS-enabled channel whose local MLS group does not yet exist,
    /// performs an external join so the device can decrypt messages in that channel.
    /// For channels whose group already exists locally (e.g. MLS DB survived logout),
    /// ensures `mlsGroupJoinedAt` is set so E2E sync has a valid cursor.
    ///
    /// - Parameter cids: The MLS-enabled channel IDs from the saved channel list payload.
    /// Rank every persisted scope before native work. Recency changes ordering, never coverage.
    private func orderedBootstrapCids(_ candidates: Set<String>) -> [ChannelId] {
        readinessLock.lock(); let active = activeBootstrapCid; readinessLock.unlock()
        let context = database.backgroundReadOnlyContext
        var dates: [String: Date] = [:]
        context.performAndWait {
            for raw in candidates {
                guard let cid = try? ChannelId(cid: raw) else { continue }
                let dto = ChannelDTO.load(cid: cid, context: context)
                let scope = dto?.mlsGroupCid ?? raw
                let date = (dto?.lastMessageAt ?? dto?.updatedAt)?.bridgeDate ?? .distantPast
                dates[scope] = max(dates[scope] ?? .distantPast, date)
            }
        }
        return dates.keys.sorted {
            if $0 == active { return true }; if $1 == active { return false }
            return dates[$0] == dates[$1] ? $0 < $1 : (dates[$0] ?? .distantPast) > (dates[$1] ?? .distantPast)
        }.compactMap { try? ChannelId(cid: $0) }
    }

    private func applyStandardSyncPage(cid: String, events: [E2eeArchiveWire], owner: () throws -> Void) throws {
        let channelId = try ChannelId(cid: cid), encoder = JSONEncoder(), decoder = JSONDecoder.default
        try database.writeAndWait { session in
            try owner()
            for event in events {
                guard event["cid"].string == cid, let type = event["type"].string else { throw E2eeArchiveError.invalidData }
                let data = event["data"]
                guard let sequence = data["event_seq"].number else { throw E2eeArchiveError.invalidData }
                if let id = data["message_id"].string, let saved = session.message(id: id),
                   let previous = saved.standardEventSequence.flatMap(UInt64.init), previous > sequence { continue }
                switch type {
                case "message_new", "message_updated", "poll_choice_new", "poll_choice_deleted", "poll_choices_updated":
                    let message = try decoder.decode(MessagePayload.self, from: encoder.encode(data["message"]))
                    guard message.encryptedData == nil else { throw E2eeArchiveError.invalidData }
                    message.canonicalEventSequence = sequence
                    try session.saveMessage(payload: message, for: channelId, syncOwnReactions: true, cache: nil)
                case "message_deleted":
                    guard let id = data["message_id"].string else { throw E2eeArchiveError.invalidData }
                    if let message = session.message(id: id) {
                        guard message.channel?.cid == cid, message.encryptedData == nil else { throw E2eeArchiveError.invalidData }
                        let at = try decoder.decode(Date.self, from: encoder.encode(event["created_at"]))
                        message.deletedAt = at.bridgeDate
                        message.standardEventSequence = String(sequence)
                    }
                case "reaction":
                    guard let id = data["message_id"].string else { throw E2eeArchiveError.invalidData }
                    if let message = session.message(id: id) {
                        guard message.channel?.cid == cid, message.encryptedData == nil else { throw E2eeArchiveError.invalidData }
                        let counts = try decoder.decode([String: Int].self, from: encoder.encode(data["reaction_counts"]))
                        let reactions = try decoder.decode([MessageReactionPayload].self, from: encoder.encode(data["latest_reactions"]))
                        message.standardEventSequence = String(sequence)
                        message.reactionCounts = counts
                        message.latestReactions = try reactions.map { try session.saveReaction(payload: $0, cache: nil).id }
                    }
                default: throw E2eeSyncApplyError.unsupportedEvent(type: type)
                }
                try owner()
            }
        }
    }

    private func prepareLiveScopes(_ scopes: Set<String>, completion: @escaping (Set<String>) -> Void) {
        // Baseline combined scope transport owns protocol/application ordering and cursors.
        completion(scopes)
    }

    func handleNewEncryptedChannels(_ cids: [ChannelId]) {
        let owner = sessionProgress.owner
        syncThrottleQueue.async { [weak self] in
            guard let self, self.sessionProgress.owns(owner) else { return }
            let scopes = Set(cids.map { self.mlsGroupCid(for: $0).rawValue })
            self.prepareLiveScopes(scopes) { [weak self] allowed in
                guard let self, self.sessionProgress.owns(owner) else { return }
                self.handlePreparedEncryptedChannels(allowed.compactMap { try? ChannelId(cid: $0) })
            }
        }
    }

    func handlePersistedEncryptedChannels(_ payload: ChannelListPayload) {
        guard let user = mlsClient.userId else { return }
        // Metadata pages publish rows/profiles early; the full session inventory owns bootstrap.
        if sessionProgress.isInventoryBootstrapDeferred { return }
        let eligible = E2eeSessionInventory.channels(roots: payload.channels, topics: [], userId: user)
        handleNewEncryptedChannels(Set(eligible.values).compactMap { try? ChannelId(cid: $0) })
    }

    func beginSessionInventory() -> SessionSyncProgress.InventoryTicket? {
        if let owner = bootstrapOwnerStamp(),
           (try? mlsClient.readRecoveryCheckpoint(key: "session_bootstrap_manifest_v1")) == owner {
            sessionProgress.deferRestoredBootstrapPresentation()
        }
        return sessionProgress.beginInventory()
    }

    // A durable bootstrap milestone is a work index, never a send/readiness permission.
    private func bootstrapOwnerStamp() -> Data? {
        guard let (user, device, signer, _) = try? recoveryControlOwner() else { return nil }
        return try? JSONEncoder().encode([user, device, signer, apiClient.encoder.baseURL.absoluteString])
    }

    private func bootstrapStamp(_ cid: String, membershipDate: Date? = nil) -> Data? {
        guard let owner = bootstrapOwnerStamp(), mlsClient.loadPendingGenerationJoin(cid: cid) == nil,
              let id = try? ChannelId(cid: cid) else { return nil }
        let marker = mlsClient.loadGenerationMarker(cid: cid)
        guard marker == nil || marker?.status == "active" else { return nil }
        var membership = membershipDate
        if membership == nil {
            e2eReadContext.performAndWait {
                membership = ChannelDTO.load(cid: id, context: self.e2eReadContext)?.membership?.memberCreatedAt?.bridgeDate
            }
        }
        guard let membership else { return nil }
        return try? JSONEncoder().encode([owner.base64EncodedString(), cid,
            String(membership.timeIntervalSince1970), String(marker?.generation ?? 0),
            marker?.groupId?.base64EncodedString() ?? "", marker?.providerPath ?? ""])
    }

    private func hasCompletedBootstrap(_ cid: String, membershipDate: Date?) -> Bool {
        guard let account = mlsClient.userId, let stamp = bootstrapStamp(cid, membershipDate: membershipDate),
              recoveryControlAllowsReady(cid: cid) else { return false }
        do {
            let store = try mlsClient.membershipMutationStore()
            guard !store.hasIntent(cid: cid), try store.load(cid: cid) == nil,
                  try durableInboxStore.localJoinReceiptProof(accountId: account, scopeCid: cid) == nil else { return false }
            return try mlsClient.readRecoveryCheckpoint(key: "session_bootstrap_v1:" + cid) == stamp
        } catch { return false }
    }

    private func checkpointBootstrap(_ cid: String, owner: UUID) {
        do {
            try performMlsMutation(cidString: cid) {
                guard self.sessionProgress.owns(owner), let stamp = self.bootstrapStamp(cid),
                      let binding = self.bootstrapOwnerStamp() else { return }
                let key = "session_bootstrap_v1:" + cid
                if try self.mlsClient.readRecoveryCheckpoint(key: key) != stamp {
                    try self.mlsClient.writeRecoveryCheckpoint(stamp, key: key)
                }
                if try self.mlsClient.readRecoveryCheckpoint(key: "session_bootstrap_manifest_v1") != binding {
                    try self.mlsClient.writeRecoveryCheckpoint(binding, key: "session_bootstrap_manifest_v1")
                }
            }
        } catch {
            log.error("[MLS] bootstrap_checkpoint result=failed " + PrivacySafeLogMetadata.errorFields(error), subsystems: .mls)
        }
    }

    func failSessionInventory(_ ticket: SessionSyncProgress.InventoryTicket, retry: @escaping () -> Void) {
        sessionProgress.failInventory(ticket, retry: retry)
    }

    /// Runs after the complete root query is durable. It never delays root/profile publication.
    func completeSessionInventory(_ ticket: SessionSyncProgress.InventoryTicket, roots: ChannelListPayload,
                                  userId: String, projectId: String, retry: @escaping () -> Void) {
        guard sessionProgress.owns(ticket) else { return }
        var query = ChannelListQuery(filter: .and([
            .in(.members, values: [.init(userId: userId, projectId: projectId)]),
            .in(.channelRoles, values: ["owner", "moder", "member"]),
            .in(.channelType, values: [ChannelType.topic.rawValue]),
            .equal(.projectId, to: projectId), .equal(.isBlocked, to: false),
            .equal(.init(rawValue: "banned"), to: false),
            .equal(.init(rawValue: "include_parent"), to: true)
        ]), messagesLimit: 0)
        query.shouldLoadAllChannels = true
        let topicsQuerySpan = syncStartupTelemetry?.beginStartupPhase(.channelQuery)
        apiClient.requestChannelMetadata(query: query) { [weak self] result in
            guard let self, self.sessionProgress.owns(ticket) else {
                topicsQuerySpan?.end()
                return
            }
            switch result {
            case .failure:
                topicsQuerySpan?.end()
                self.sessionProgress.failInventory(ticket, retry: retry)
            case .success(let topics):
                let size = max(1, query.pagination.pageSize)
                let batches = stride(from: 0, to: topics.channels.count, by: size).map {
                    Array(topics.channels[$0..<min($0 + size, topics.channels.count)])
                }
                WatchedChannelPageWriter.save(batches, persist: { batch, acknowledge in
                    self.database.write({ session in
                        guard self.sessionProgress.owns(ticket) else { throw E2eeMessageEpochRecoveryError.ownerReleased }
                        try roots.sessionOwner?(); try topics.sessionOwner?()
                        for row in batch { _ = try session.saveChannel(payload: row, query: nil, cache: nil) }
                    }, completion: acknowledge)
                }, completion: { [weak self] error in
                    topicsQuerySpan?.end()
                    guard let self, self.sessionProgress.owns(ticket) else { return }
                    guard error == nil else { self.sessionProgress.failInventory(ticket, retry: retry); return }
                    self.syncThrottleQueue.async { [weak self] in
                        guard let self, self.sessionProgress.owns(ticket) else { return }
                        do { try roots.sessionOwner?(); try topics.sessionOwner?() }
                        catch { self.sessionProgress.failInventory(ticket, retry: retry); return }
                        let inventory: (channels: [String: String], standard: [String: Bool])
                        do {
                            inventory = try self.currentEligibleInventory(E2eeSessionInventory.channels(
                                roots: roots.channels, topics: topics.channels, userId: userId, includingStandard: true), userId: userId)
                        } catch { self.sessionProgress.failInventory(ticket, retry: retry); return }
                        let owner = ticket.session
                        for (key, ready) in inventory.standard {
                            self.sessionProgress.record(scope: key, result: ready ? .ready : .blocked, owner: owner)
                        }
                        let scopes = Set(inventory.channels.values).filter { !$0.hasPrefix(Self.standardProgressPrefix) }
                        var joinedDates: [String: Date] = [:]
                        let context = self.database.backgroundReadOnlyContext
                        context.performAndWait {
                            let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
                            request.predicate = NSPredicate(format: "cid IN %@", Array(scopes))
                            request.relationshipKeyPathsForPrefetching = ["membership"]
                            for row in (try? context.fetch(request)) ?? [] {
                                joinedDates[row.cid] = row.membership?.memberCreatedAt?.bridgeDate
                            }
                        }
                        let restored = scopes.filter { joinedDates[$0] != nil && self.hasCompletedBootstrap($0, membershipDate: joinedDates[$0]) }
                        self.readinessLock.lock(); self.dormantBootstrapScopes.formUnion(restored); self.readinessLock.unlock()
                        self.sessionProgress.restoreBootstrapMilestones(Set(restored), owner: owner)
                        if !restored.isEmpty {
                            self.syncStartupTelemetry?.markStartupMilestone(.firstChannelReady)
                        }
                        self.sessionProgress.finishInventory(ticket, channels: inventory.channels, retry: { [weak self] in
                            self?.retrySessionReadiness(owner: owner)
                        })
                        let encrypted = Set(inventory.channels.values).filter { !$0.hasPrefix(Self.standardProgressPrefix) }
                        if encrypted.isEmpty, let stamp = self.bootstrapOwnerStamp() {
                            try? self.mlsClient.writeRecoveryCheckpoint(stamp, key: "session_bootstrap_manifest_v1")
                        }
                        self.handlePreparedEncryptedChannels(encrypted.compactMap { try? ChannelId(cid: $0) })
                    }
                })
            }
        }
    }

    /// Recheck membership after asynchronous pages/writes, without per-channel SQL or model mapping.
    /// A removal that arrived during inventory must not be resurrected by its earlier snapshot.
    private static let standardProgressPrefix = "standard|"

    private func currentEligibleInventory(_ inventory: [String: String], userId: String) throws -> (channels: [String: String], standard: [String: Bool]) {
        let context = database.backgroundReadOnlyContext
        return try context.performAndWait {
            var result: [String: String] = [:], standard: [String: Bool] = [:]
            let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
            request.predicate = NSPredicate(format: "cid IN %@", Array(Set(inventory.keys).union(inventory.values)))
            request.relationshipKeyPathsForPrefetching = ["membership", "membership.user"]
            let fetched = try context.fetch(request)
            var rows = Dictionary(uniqueKeysWithValues: fetched.map { ($0.cid, $0) })
            let parents = Set(fetched.compactMap(\.parentcid)).subtracting(rows.keys)
            if !parents.isEmpty {
                let parentRequest = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
                parentRequest.predicate = NSPredicate(format: "cid IN %@", Array(parents))
                parentRequest.relationshipKeyPathsForPrefetching = ["membership", "membership.user"]
                for row in try context.fetch(parentRequest) { rows[row.cid] = row }
            }
            for cid in inventory.keys {
                guard let row = rows[cid], row.deletedAt == nil, !row.isClosedTopic else { continue }
                let scope = row.mlsGroupCid
                let membership = row.membership ?? (scope != cid ? rows[scope]?.membership : nil)
                guard let member = membership, member.user.userId == userId, member.isJoined,
                      !member.isBanned, !member.isBlocked else { continue }
                let encrypted = row.mlsEnabled || (row.gate?.boolValue != true && scope != cid && rows[scope]?.mlsEnabled == true)
                if encrypted { result[cid] = scope }
                else {
                    let key = Self.standardProgressPrefix + cid
                    result[cid] = key
                    // Equivalent to Channel.canSendMessage, without eager relationship/model mapping.
                    standard[key] = row.memberCapabilities?.contains(ChannelCapability.sendMessage.rawValue) == true
                        || row.membership?.channelRoleRaw != MemberRole.member.rawValue
                }
            }
            return (result, standard)
        }
    }

    private func retireInventoryChannel(_ cid: ChannelId, topics: [ChannelId] = []) {
        let owner = sessionProgress.owner
        var removed = Set(topics.map(\.rawValue)); removed.insert(cid.rawValue)
        if cid.type != .topic {
            e2eReadContext.performAndWait {
                let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
                request.predicate = NSPredicate(format: "parentcid == %@", cid.rawValue)
                if let children = try? self.e2eReadContext.fetch(request) { removed.formUnion(children.map(\.cid)) }
            }
            sessionProgress.excludeScope(cid.rawValue, owner: owner)
        }
        sessionProgress.excludeChannels(removed, owner: owner)
        clearRealtimeState(forCids: removed, scope: mlsGroupCid(for: cid) == cid ? cid.rawValue : nil)
        if mlsGroupCid(for: cid) == cid {
            bootstrapQueue.completeInvitationSync(cid)
            setReadiness(.needsRetry, for: cid.rawValue)
        }
    }

    private func observedScopeMembership(_ cid: String) -> Bool? {
        var allowed: Bool?
        e2eReadContext.performAndWait {
            guard let channelId = try? ChannelId(cid: cid), let dto = ChannelDTO.load(cid: channelId, context: self.e2eReadContext) else { return }
            allowed = dto.deletedAt == nil && dto.membership?.isJoined == true
                && dto.membership?.isBanned != true && dto.membership?.isBlocked != true
                && dto.membership?.user.userId == self.mlsClient.userId
        }
        return allowed
    }

    private enum WelcomeAdmission { case admitted, waiting, obsolete }

    private func welcomeAdmission(in cid: ChannelId, accountId: String, eventDate: Date,
                                  generation: Int, epoch: Int) -> WelcomeAdmission {
        let inMemoryAuthoritativeGen = authoritativeGroupGeneration(for: cid.rawValue)
        let (admission, olderBinding, persistedAuthoritativeGen): (WelcomeAdmission, Bool, UInt64?) = e2eReadContext.performAndWait {
            guard let channel = ChannelDTO.load(cid: cid, context: e2eReadContext) else { return (.waiting, false, nil) }
            if channel.deletedAt != nil { return (.obsolete, false, nil) }
            let storedGen = channel.mlsGroupGeneration?.uint64Value
            guard let member = channel.membership, member.user.userId == accountId else { return (.waiting, false, storedGen) }
            let invitationAt = member.memberCreatedAt?.bridgeDate
            // Match Bellboy's membership lookback for a Welcome persisted in the same timestamp bucket.
            if let invitationAt, eventDate < invitationAt.addingTimeInterval(-0.001) {
                return (.obsolete, false, storedGen)
            }
            guard member.isJoined, !member.isBanned, !member.isBlocked else { return (.waiting, false, storedGen) }
            let olderBinding = invitationAt.map { invitationAt in
                channel.mlsGroupJoinedAt.map { $0.bridgeDate < invitationAt } ?? false
            } ?? false
            return (.admitted, olderBinding, storedGen)
        }
        if admission == .admitted {
            let requiredGen: UInt64? = {
                switch (inMemoryAuthoritativeGen, persistedAuthoritativeGen) {
                case let (a?, b?): return max(a, b)
                case let (a?, nil): return a
                case let (nil, b?): return b
                case (nil, nil): return nil
                }
            }()
            if let requiredGen, generation < 0 || UInt64(generation) < requiredGen {
                // Stale Welcome from an earlier MLS group generation: discard so accept/bootstrap
                // falls through to External Join at the authoritative generation (`B04`).
                return .obsolete
            }
        }
        if olderBinding, generation == 0,
           let local = try? mlsClient.loadGroup(with: cid.rawValue),
           let epoch = UInt64(exactly: epoch), local.epoch() < epoch {
            // H5 removal retires this older binding. Do not mark the successor consumed first.
            return .waiting
        }
        return admission
    }

    private func retrySessionReadiness(owner: UUID) {
        syncThrottleQueue.async { [weak self] in
            guard let self, self.sessionProgress.owns(owner) else { return }
            let incomplete = self.sessionProgress.incompleteScopes
            let standardIds = incomplete.filter { $0.hasPrefix(Self.standardProgressPrefix) }.map { String($0.dropFirst(Self.standardProgressPrefix.count)) }
            if let user = self.mlsClient.userId, !standardIds.isEmpty {
                do {
                    let current = try self.currentEligibleInventory(Dictionary(uniqueKeysWithValues: standardIds.map { ($0, $0) }), userId: user)
                    for cid in standardIds where current.channels[cid] == nil { self.sessionProgress.excludeChannel(cid, owner: owner) }
                    for (key, ready) in current.standard { self.sessionProgress.record(scope: key, result: ready ? .ready : .blocked, owner: owner) }
                } catch { /* Keep truthful partial; a store failure is never Ready. */ }
            }
            let cids = self.orderedBootstrapCids(incomplete.filter { !$0.hasPrefix(Self.standardProgressPrefix) })
            for cid in cids { self.setReadiness(.restoring, for: cid.rawValue) }
            self.sessionProgress.installInventoryRetry(owner: owner) { [weak self] in self?.retrySessionReadiness(owner: owner) }
            if self.bootstrapQueue.enqueue(cids) { self.runNextBootstrap() }
        }
    }

    /// A genuinely new connection may resume a settled transport failure once. Metadata
    /// refresh, foreground, pong and duplicate notifications cannot renew that budget.
    func resumeBootstrapAfterConnection(_ connectionId: String) {
        let owner = sessionProgress.owner
        readinessLock.lock()
        guard lastBootstrapConnectionId != connectionId else { readinessLock.unlock(); return }
        lastBootstrapConnectionId = connectionId
        let failed = readinessByCid.compactMap { $0.value == .infrastructureRetryable ? $0.key : nil }
        readinessLock.unlock()
        guard !failed.isEmpty else { return }
        syncThrottleQueue.async { [weak self] in
            guard let self, self.sessionProgress.owns(owner) else { return }
            let cids = self.orderedBootstrapCids(Set(failed)).filter {
                self.observedScopeMembership($0.rawValue) == true && !self.bootstrapQueue.contains($0)
            }
            for cid in cids { self.setReadiness(.restoring, for: cid.rawValue) }
            if self.bootstrapQueue.enqueue(cids) { self.runNextBootstrap() }
        }
    }

    private func handlePreparedEncryptedChannels(_ cids: [ChannelId]) {
        let ordered = orderedBootstrapCids(Set(cids.map(\.rawValue)))
        // Discovery is not retry authority: repeated metadata/foreground callbacks do not
        // restart a failed budget. Explicit open/retry and authoritative events still can.
        let candidates = ordered.filter { cid in
            readinessLock.lock(); defer { readinessLock.unlock() }
            if dormantBootstrapScopes.contains(cid.rawValue) { return false }
            guard readinessByCid[cid.rawValue] == nil else { return false }
            readinessByCid[cid.rawValue] = .restoring
            return true
        }
        let enqueueLegacy: ([ChannelId]) -> Void = { [weak self] remaining in
            guard let self else { return }
            // Reserve the whole continuation before starting its first scope. Every scope uses
            // runNextBootstrap's existing local/Welcome/retained-candidate/admission decisions.
            if self.bootstrapQueue.enqueue(remaining) || remaining.isEmpty { self.runNextBootstrap() }
        }
        guard batchExternalJoinConfig.clientFeatureEnabled,
              mlsRolloutControls.partialWelcomeFallbackEnabled,
              candidates.count > 1 else {
            enqueueLegacy(candidates)
            return
        }

        let owner = sessionProgress.owner
        let dispatchWithCapabilities: (ServerCapabilitiesPayload) -> Void = { [weak self] capabilities in
            guard let self, self.sessionProgress.owns(owner) else { return }
            guard capabilities.features.batchExternalJoin else {
                enqueueLegacy(candidates)
                return
            }
            let (batchEligible, singleLegacy) = self.partitionBatchExternalJoinCandidates(candidates)
            guard batchEligible.count >= 2 else {
                enqueueLegacy(candidates)
                return
            }
            if !singleLegacy.isEmpty {
                enqueueLegacy(singleLegacy)
            }
            self.readinessLock.lock()
            let activeFg = self.activeBootstrapCid
            self.readinessLock.unlock()
            let explicitFg: Set<String> = activeFg.map { [$0] } ?? []
            Task { [weak self] in
                guard let self, self.sessionProgress.owns(owner) else { return }
                let report = await self.batchExternalJoinChannels(
                    cids: batchEligible,
                    explicitForegroundCids: explicitFg,
                    requiresActiveMemberRecovery: false,
                    autoSelectTopForeground: true
                )
                guard self.sessionProgress.owns(owner) else { return }
                self.settleBatchExternalJoinBootstrapOutcomes(batchEligible, report: report, owner: owner)
            }
        }

        if let cached = apiClient.cachedServerCapabilities {
            dispatchWithCapabilities(cached)
        } else {
            apiClient.fetchServerCapabilities { capabilities in
                dispatchWithCapabilities(capabilities)
            }
        }
    }

    func localGroupEpoch(for cid: ChannelId, completion: @escaping (UInt64?) -> Void) {
        let groupCid = mlsGroupCid(for: cid).rawValue
        let user = mlsClient.userId
        mutationExecutor.enqueue(scopeIds: [groupCid], priority: .low) { [weak self] in
            guard let self, self.mlsClient.userId == user else { completion(nil); return }
            completion(self.mlsClient.localGroupEpoch(cid: groupCid))
        }
    }

    #if DEBUG
    func readOnlyGroupStateSnapshot(cid: ChannelId) throws -> [String: Any] {
        let scope = mlsGroupCid(for: cid).rawValue
        return try performMlsMutation(cidString: scope) {
            func hash(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
            var row: [String: Any] = ["cid": cid.rawValue, "scope_cid": scope,
                "generation": self.mlsClient.loadGenerationMarker(cid: scope)?.generation ?? 0,
                "readiness": self.readiness(for: cid).rawValue]
            self.durableApplyLock.lock()
            row["scope_blocked"] = self.blockedDurableScopes.contains(scope)
            self.durableApplyLock.unlock()
            if let account = self.mlsClient.userId {
                row["pending_events"] = try self.durableInboxStore.loadPendingEvents(accountId: account, scopeCid: scope).count
                row["apply_cursor_event_id"] = try self.durableInboxStore.applyCursor(accountId: account, scopeCid: scope)?.eventId
            }
            do {
                let group = try self.mlsClient.loadGroup(with: scope)
                let members = group.members().sorted { $0.index < $1.index }
                let roster = members.map { ["index": $0.index, "user_id": $0.userId,
                    "signer_sha256": hash($0.signatureKey)] as [String: Any] }
                let ownSigner = self.mlsClient.identity.map { hash($0.signaturePublicKey()) }
                row["loaded"] = true
                row["epoch"] = group.epoch()
                row["operational"] = group.isOperational()
                row["group_id_sha256"] = hash(group.groupId())
                row["own_leaf_index"] = group.ownLeafIndex()
                row["own_signer_present"] = ownSigner.map { signer in members.contains { hash($0.signatureKey) == signer } } ?? false
                row["roster"] = roster
                row["member_count"] = members.count
                row["roster_sha256"] = hash(Data(members.map { "\($0.index)|\($0.userId)|\(hash($0.signatureKey))" }.joined(separator: "\n").utf8))
            } catch {
                row["loaded"] = false
                row["read_error_class"] = MlsIncomingTrace.errorClass(error)
            }
            return row
        }
    }
    #endif

    /// Pure in-memory, non-blocking check matching Web's `hasSecureSessionIssue` semantics.
    func hasChannelSyncError(for channel: Channel) -> Bool {
        guard channel.isE2eeEnabled else { return false }
        let cidString = channel.cid.rawValue
        let scopeCid = channel.parentCid?.rawValue ?? cidString
        if sessionProgress.hasChannelSyncError(for: cidString)
            || sessionProgress.hasChannelSyncError(for: scopeCid) {
            return true
        }
        guard let state = trackedReadiness(for: scopeCid) else { return false }
        switch state {
        case .needsRetry, .failed, .infrastructureRetryable,
             .manualInterventionRequired, .clientUpgradeRequired,
             .waitingForRepair, .degradedNeedsUserRetry:
            return true
        default:
            return false
        }
    }

    func readiness(for cid: ChannelId) -> E2eeChannelReadiness {
        let groupCid = mlsGroupCid(for: cid).rawValue
        if !recoveryControlAllowsReady(cid: groupCid) {
            if let state = trackedReadiness(for: groupCid), ![.ready, .recovered, .historyIncomplete].contains(state) {
                return state
            }
            return .restoring
        }
        if let store = try? mlsClient.membershipMutationStore(),
           store.hasIntent(cid: groupCid) || (try? store.load(cid: groupCid)) != nil { return .needsRetry }
        readinessLock.lock()
        let catchupTarget = bootstrapCatchupTargetEpochs[groupCid]
        let state = readinessByCid[groupCid]
        readinessLock.unlock()
        if resyncCoordinator.isDegradedNeedsUserRetry(cid: groupCid),
           !(state.map { [.ready, .recovered, .historyIncomplete].contains($0) } ?? false) {
            return .degradedNeedsUserRetry
        }
        if let catchupTarget {
            let localEpoch = (try? mlsClient.loadGroup(with: groupCid).epoch()) ?? 0
            if localEpoch < catchupTarget {
                return state ?? .restoring
            }
        }
        if let state {
            if [.ready, .recovered, .historyIncomplete].contains(state),
               mlsClient.hasNonOperationalGroup(cid: groupCid) {
                return resyncCoordinator.isDegradedNeedsUserRetry(cid: groupCid)
                    ? .degradedNeedsUserRetry : .needsRetry
            }
            return state
        }
        return mlsClient.isGroupLoaded(cid: groupCid)
            && !mlsClient.hasNonOperationalGroup(cid: groupCid) ? .ready : .restoring
    }

    /// Returns the current per-channel External Commit Resync budget & cooldown snapshot (`B09`).
    func resyncState(for cid: ChannelId) -> MlsChannelResyncBudgetState {
        resyncCoordinator.state(for: mlsGroupCid(for: cid).rawValue)
    }

    /// Resets the local per-channel External Commit Resync retry budget (`B09`).
    ///
    /// By default (`clearCooldown == false`), respects any active server `Retry-After` cooldown
    /// and leaves `.degradedNeedsUserRetry` intact until cooldown elapses. Pass `clearCooldown: true`
    /// only for explicit forced resets (e.g. session reset).
    @discardableResult
    func resetExternalCommitResyncBudget(for cid: ChannelId, clearCooldown: Bool = false) -> Bool {
        let groupCid = mlsGroupCid(for: cid).rawValue
        let cleared = resyncCoordinator.resetBudget(
            for: groupCid,
            clearCooldown: clearCooldown,
            endpoint: "user_retry"
        )
        if cleared, trackedReadiness(for: groupCid) == .degradedNeedsUserRetry {
            setReadiness(.needsRetry, for: groupCid)
        }
        return cleared
    }

    /// Explicit user-initiated retry for a channel in `.degradedNeedsUserRetry` (`B09`).
    ///
    /// Respects any active server `Retry-After` cooldown (`clearCooldown: false`): while
    /// `now < cooldownUntil`, issues 0 fresh Resync POSTs and leaves `.degradedNeedsUserRetry`
    /// intact (while keeping receipt-only recovery of an already-staged checkpoint free).
    func retryExternalCommitResync(
        for cid: ChannelId,
        completion: @escaping (E2eeChannelReadiness) -> Void
    ) {
        let groupCid = mlsGroupCid(for: cid)
        let hasPendingCandidate = mlsClient.loadPendingGenerationJoin(cid: groupCid.rawValue)?.externalJoinBody != nil
        let cleared = resyncCoordinator.resetBudget(
            for: groupCid.rawValue,
            clearCooldown: false,
            endpoint: "user_retry"
        )
        if cleared, trackedReadiness(for: groupCid.rawValue) == .degradedNeedsUserRetry {
            setReadiness(.needsRetry, for: groupCid.rawValue)
        }
        guard cleared || hasPendingCandidate else {
            completion(readiness(for: groupCid))
            return
        }
        ensureE2eeReady(for: groupCid, userInitiatedRetry: true, completion: completion)
    }

    private func activePrioritySyncCid(in candidates: Set<String>) -> String? {
        readinessLock.lock()
        let active = activeBootstrapCid
        let requested = prioritySyncRequestedCids
        readinessLock.unlock()
        if let active, candidates.contains(active), requested.contains(active) {
            return active
        }
        return requested.first(where: { candidates.contains($0) })
    }

    private enum ForegroundPostConnectSyncAction {
        case alreadySynced
        case prioritizeActiveRun
        case triggerScopedSync
    }

    private func foregroundPostConnectSyncAction(for scopeCid: String) -> ForegroundPostConnectSyncAction {
        syncLock.lock()
        defer { syncLock.unlock() }
        if isSyncing && activeSyncCids.contains(scopeCid) && !publishedCompletedSyncScopes.contains(scopeCid) {
            return .prioritizeActiveRun
        }
        // #12-audit Scenario 1: Background post-join skip marked `needs_catchup = true`; opening
        // the channel in foreground MUST force immediate P1 catch-up from the safe cursor!
        if needsCatchupScopes.contains(scopeCid) {
            return .triggerScopedSync
        }
        if connectionSyncEpoch > 0 {
            return (postConnectSyncedEpochByScope[scopeCid] ?? 0) < connectionSyncEpoch
                ? .triggerScopedSync : .alreadySynced
        }
        return liveSyncCoverage[scopeCid] == nil ? .triggerScopedSync : .alreadySynced
    }

    private func triggerForegroundPostConnectSyncIfNeeded(for scopeCid: String) {
        switch foregroundPostConnectSyncAction(for: scopeCid) {
        case .alreadySynced:
            return
        case .prioritizeActiveRun:
            readinessLock.lock()
            prioritySyncRequestedCids.insert(scopeCid)
            readinessLock.unlock()
            if unifiedSyncSchedulerEnabled {
                let scheduler = unifiedSyncScheduler
                Task { await scheduler.promotePendingScope(cid: scopeCid, to: .p1High) }
            }
        case .triggerScopedSync:
            readinessLock.lock()
            prioritySyncRequestedCids.insert(scopeCid)
            readinessLock.unlock()
            if unifiedSyncSchedulerEnabled {
                let scheduler = unifiedSyncScheduler
                Task { await scheduler.promotePendingScope(cid: scopeCid, to: .p1High) }
            }
            runSync(forCidStrings: [scopeCid], telemetryTrigger: .channelOpen, completion: nil)
        }
    }

    func ensureE2eeReady(
        for cid: ChannelId,
        userInitiatedRetry: Bool = false,
        completion: @escaping (E2eeChannelReadiness) -> Void
    ) {
        let groupCid = mlsGroupCid(for: cid)
        readinessLock.lock(); activeBootstrapCid = groupCid.rawValue; dormantBootstrapScopes.remove(groupCid.rawValue); readinessLock.unlock()
        parallelSyncScheduler.setActiveScope(groupCid.rawValue)
        let hasPendingCandidate = mlsClient.loadPendingGenerationJoin(cid: groupCid.rawValue)?.externalJoinBody != nil
        if userInitiatedRetry {
            if resyncCoordinator.remainingCooldownSeconds(for: groupCid.rawValue) != nil {
                _ = resyncCoordinator.resetBudget(for: groupCid.rawValue, clearCooldown: false, endpoint: "user_retry")
                if !hasPendingCandidate {
                    completion(readiness(for: groupCid))
                    return
                }
            } else if resyncCoordinator.isDegradedNeedsUserRetry(cid: groupCid.rawValue) {
                if resyncCoordinator.resetBudget(for: groupCid.rawValue, clearCooldown: false, endpoint: "user_retry") {
                    setReadiness(.needsRetry, for: groupCid.rawValue)
                }
            }
        }
        let current = readiness(for: groupCid)
        if current == .degradedNeedsUserRetry && !userInitiatedRetry && !hasPendingCandidate {
            completion(.degradedNeedsUserRetry)
            return
        }
        if current == .ready || current == .recovered || current == .historyIncomplete {
            syncStartupTelemetry?.markStartupMilestone(.firstChannelReady)
            triggerForegroundPostConnectSyncIfNeeded(for: groupCid.rawValue)
            completion(current)
            return
        }
        // Rule 8: Unready foreground E2EE channel promotes readiness work onto P0 Reserved Foreground Slot.
        if unifiedSyncSchedulerEnabled {
            let scheduler = unifiedSyncScheduler
            Task { await scheduler.promotePendingScope(cid: groupCid.rawValue, to: .p0Critical) }
        }
        let controlBlocked = (try? installedRecoveryControl(cid: groupCid.rawValue))?.control.action == .manualInterventionRequired
        if E2eeSelfHealingPolicy.shouldEscalateManualRetry(
            current,
            manualInterventionRequired: controlBlocked,
            userInitiatedRetry: userInitiatedRetry
        ) {
            resetAutoHealState()
            syncLock.lock()
            realtimeGapScopes.remove(groupCid.rawValue)
            syncLock.unlock()
            realtimeGapGate.unlockScope(groupCid.rawValue)
            scheduleDurableDrain(cid: groupCid, cidString: groupCid.rawValue, resetProtocolBlock: true)
            if (try? mlsClient.loadGroup(with: groupCid.rawValue)) != nil {
                log.info("[E2ESyncHealth] manual_retry_escalate scope=\(groupCid.rawValue)", subsystems: .mls)
                let owner = sessionProgress.owner
                recoverRetainedGroups([groupCid]) { [weak self] in
                    guard let self else { return }
                    guard self.sessionProgress.owns(owner) else {
                        completion(self.readiness(for: groupCid))
                        return
                    }
                    let updated = self.readiness(for: groupCid)
                    if updated == .ready || updated == .recovered || updated == .historyIncomplete
                        || updated == .degradedNeedsUserRetry {
                        if updated != .degradedNeedsUserRetry {
                            self.syncStartupTelemetry?.markStartupMilestone(.firstChannelReady)
                            self.triggerForegroundPostConnectSyncIfNeeded(for: groupCid.rawValue)
                        }
                        completion(updated)
                        return
                    }
                    self.readinessLock.lock()
                    self.prioritySyncRequestedCids.insert(groupCid.rawValue)
                    self.readinessCallbacks[groupCid.rawValue, default: []].append(completion)
                    self.readinessLock.unlock()
                    if self.bootstrapQueue.enqueuePriority(groupCid) { self.runNextBootstrap() }
                }
                return
            }
        }
        readinessLock.lock()
        prioritySyncRequestedCids.insert(groupCid.rawValue)
        readinessCallbacks[groupCid.rawValue, default: []].append(completion)
        readinessLock.unlock()
        if bootstrapQueue.enqueuePriority(groupCid) { runNextBootstrap() }
    }

    func refreshForegroundHistory(_ cid: ChannelId) {
        let assertOwner = captureHistorySessionOwner()
        syncThrottleQueue.async { [weak self] in
            guard (try? assertOwner()) != nil else { return }
            self?.retryRequestedHistoryPage(for: cid)
        }
    }

    /// Resolve only metadata committed for the visible timeline. A missing topic row
    /// cannot authorize treating that topic as an independently encrypted group.
    private func foregroundGroup(for cid: ChannelId) -> (id: ChannelId, minimumEpoch: UInt64)? {
        var group: (ChannelId, UInt64)?
        e2eReadContext.performAndWait {
            guard let row = ChannelDTO.load(cid: cid, context: e2eReadContext),
                  row.isE2eeEnabled, row.deletedAt == nil else { return }
            if let member = row.membership {
                guard member.isJoined, !member.isBanned, !member.isBlocked,
                      member.user.userId == mlsClient.userId else { return }
            }
            guard let id = try? ChannelId(cid: row.mlsGroupCid) else { return }
            let scope = id == cid ? row : ChannelDTO.load(cid: id, context: e2eReadContext)
            group = (id, UInt64(max(scope?.mlsEpoch ?? 0, row.mlsEpoch, 0)))
        }
        guard let group, observedScopeMembership(group.0.rawValue) == true else { return nil }
        return group
    }

    func prepareForegroundConversation(
        _ cid: ChannelId, completion: @escaping (E2eeChannelReadiness?) -> Void
    ) {
        let owner = sessionProgress.owner
        let assertOwner = captureHistorySessionOwner()
        syncThrottleQueue.async { [weak self] in
            guard let self, self.sessionProgress.owns(owner), (try? assertOwner()) != nil else { return }
            guard let group = self.foregroundGroup(for: cid) else { completion(nil); return }
            let raw = group.id.rawValue
            self.readinessLock.lock()
            guard self.sessionProgress.owns(owner) else { self.readinessLock.unlock(); return }
            self.activeBootstrapCid = raw
            self.dormantBootstrapScopes.remove(raw)
            self.prioritySyncRequestedCids.insert(raw)
            self.readinessCallbacks[raw, default: []].append { state in
                guard (try? assertOwner()) != nil else { return }
                completion(state)
            }
            let shouldCheck = self.foregroundProofs.insert(raw).inserted
            self.readinessLock.unlock()
            self.parallelSyncScheduler.setActiveScope(raw)
            guard shouldCheck else { return }

            self.mutationExecutor.enqueue(scopeIds: [raw], priority: .high) { [weak self] in
                guard let self, self.sessionProgress.owns(owner), (try? assertOwner()) != nil else { return }
                let state = self.trackedReadiness(for: raw)
                if state == .clientUpgradeRequired || state == .manualInterventionRequired || state == .degradedNeedsUserRetry {
                    self.setReadiness(state ?? .needsRetry, for: raw)
                } else if let user = self.mlsClient.userId,
                          (try? self.durableInboxStore.loadPendingPrefix(accountId: user, scopeCid: raw, limit: 1).isEmpty) == true,
                          self.canPublishReady(scope: raw, owner: owner, minimumEpoch: group.minimumEpoch) {
                    self.setReadiness(.ready, for: raw)
                    self.triggerForegroundPostConnectSyncIfNeeded(for: raw)
                }

                self.readinessLock.lock()
                let pending = self.sessionProgress.owns(owner) && self.readinessCallbacks[raw]?.isEmpty == false
                if !pending { self.foregroundProofs.remove(raw) }
                self.readinessLock.unlock()
                if pending {
                    if self.bootstrapQueue.takeLocalAccept(group.id) {
                        self.syncThrottleQueue.async { [weak self] in
                            guard let self, self.sessionProgress.owns(owner) else { return }
                            if self.bootstrapQueue.beginForegroundInvitation(group.id) {
                                self.startBootstrap(group.id)
                            } else if self.bootstrapQueue.enqueuePriority(group.id) {
                                self.runNextBootstrap()
                            }
                        }
                    } else if self.bootstrapQueue.enqueuePriority(group.id) {
                        self.runNextBootstrap()
                    }
                }
            }
        }
    }

    private func syncExistingGroupsInBatches(
        _ cids: [ChannelId],
        batchSize: Int,
        completion: @escaping () -> Void
    ) {
        guard !cids.isEmpty else {
            completion()
            return
        }
        let batch = Array(cids.prefix(batchSize))
        let remaining = Array(cids.dropFirst(batch.count))
        batch.forEach { setReadiness(.syncing, for: $0.rawValue) }
        let batchTrigger = syncStartupTelemetry?.startupSyncTrigger() ?? .coldLogin
        performE2eChannelSync(cids: Set(batch.map(\.rawValue)), telemetryTrigger: batchTrigger) { [weak self] in
            guard let self else { return }
            self.recoverRetainedGroups(Array(batch)) { [weak self] in
                guard let self else { return }
                for cid in batch {
                    self.setReadiness(self.bootstrapCompletionState(for: cid), for: cid.rawValue)
                }
                self.syncExistingGroupsInBatches(remaining, batchSize: batchSize, completion: completion)
            }
        }
    }

    private func hasRetainedReplayBlock(_ cid: String) -> Bool {
        retainedReplayLock.lock()
        defer { retainedReplayLock.unlock() }
        return retainedReplayBlockedCids.contains(cid)
    }

    func setRetainedReplayBlock(_ cid: String, blocked: Bool) {
        retainedReplayLock.lock()
        defer { retainedReplayLock.unlock() }
        if blocked { retainedReplayBlockedCids.insert(cid) }
        else { retainedReplayBlockedCids.remove(cid) }
    }

    private func recoverRetainedGroups(_ cids: [ChannelId], completion: @escaping () -> Void) {
        guard let cid = cids.first else { completion(); return }
        recoverRetainedGroupIfBehind(cid: cid) { [weak self] in
            self?.recoverRetainedGroups(Array(cids.dropFirst()), completion: completion)
        }
    }

    private enum RetainedReplayOutcome {
        case caughtUp
        case historyGap
        case blocked
        case transientFailure
    }

    private func recoverRetainedGroupIfBehind(cid: ChannelId, completion: @escaping () -> Void) {
        guard mlsRolloutControls.historicalReplayEnabled,
              loadMlsRebootstrapCheckpoint(cid: cid.rawValue) == nil else {
            completion(); return
        }
        // B09: Lost-response recovery of an already-staged External Commit Resync candidate MUST
        // reconcile via canonical receipt without creating a duplicate resync, while bounding any
        // resumed `outcome_unknown` POST replay to the 3-attempt resync budget.
        if let pendingMarker = mlsClient.loadPendingGenerationJoin(cid: cid.rawValue),
           pendingMarker.externalJoinBody != nil {
            _ = recoverExternalJoinIfNeeded(
                cid: cid,
                replaceRetainedGroup: pendingMarker.isResync ?? true
            ) { [weak self] error in
                guard let self else { completion(); return }
                if error == nil {
                    self.setRetainedReplayBlock(cid.rawValue, blocked: false)
                    self.scheduleDurableDrain(cid: cid, cidString: cid.rawValue, resetProtocolBlock: true)
                    self.performE2eChannelSync(cids: [cid.rawValue], telemetryTrigger: .postExternalJoin) {
                        self.reDecryptPendingMessages(in: cid, trigger: "retained_recovery")
                        self.setReadiness(self.bootstrapCompletionState(for: cid), for: cid.rawValue)
                        completion()
                    }
                    return
                }
                if self.resyncCoordinator.isDegradedNeedsUserRetry(cid: cid.rawValue) {
                    self.setReadiness(.degradedNeedsUserRetry, for: cid.rawValue)
                }
                completion()
            }
            return
        }
        if resyncCoordinator.isDegradedNeedsUserRetry(cid: cid.rawValue) {
            setReadiness(.degradedNeedsUserRetry, for: cid.rawValue)
            completion(); return
        }
        guard !hasLocalJoinReceipt(for: cid.rawValue),
              let group = try? mlsClient.loadGroup(with: cid.rawValue) else {
            completion(); return
        }
        var serverEpoch = 0
        let readContext = database.backgroundReadOnlyContext
        readContext.performAndWait {
            serverEpoch = ChannelDTO.load(cid: cid, context: readContext)?.mlsEpoch ?? 0
        }
        let nonOperationalInitially = mlsClient.hasNonOperationalGroup(cid: cid.rawValue)
        guard group.epoch() < UInt64(max(0, serverEpoch))
            || isScopeBlocked(cid.rawValue)
            || nonOperationalInitially else {
            completion(); return
        }
        apiClient.request(endpoint: .mlsGeneration(cid: cid)) { [weak self] result in
            guard let self else { return }
            guard case .success(let state) = result,
                  state.isValidIdentity(installedGeneration: self.groupGeneration(for: cid)),
                  state.groupGeneration == self.groupGeneration(for: cid),
                  state.capability.protocolVersion == MlsRebootstrapCapabilityPayload.currentProtocolVersion else {
                completion(); return
            }
            let currentLocalEpoch = (try? self.mlsClient.loadGroup(with: cid.rawValue).epoch()) ?? group.epoch()
            let isNonOperational = self.mlsClient.hasNonOperationalGroup(cid: cid.rawValue)
            guard state.currentEpoch > Int(currentLocalEpoch)
                || (isNonOperational && state.currentEpoch >= Int(currentLocalEpoch)) else {
                completion(); return
            }
            let finishRecovery = { [weak self] in
                guard let self else { return }
                let localEpoch = (try? self.mlsClient.loadGroup(with: cid.rawValue).epoch()) ?? 0
                let nonOperational = self.mlsClient.hasNonOperationalGroup(cid: cid.rawValue)
                let canReplaceRetained = (self.hasRetainedReplayBlock(cid.rawValue) && localEpoch < UInt64(state.currentEpoch))
                    || (nonOperational && localEpoch <= UInt64(state.currentEpoch))
                guard canReplaceRetained else {
                    completion(); return
                }
                self.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
                    if error == nil {
                        self.setRetainedReplayBlock(cid.rawValue, blocked: false)
                        self.scheduleDurableDrain(cid: cid, cidString: cid.rawValue, resetProtocolBlock: true)
                        self.performE2eChannelSync(cids: [cid.rawValue], telemetryTrigger: .postExternalJoin) {
                            self.reDecryptPendingMessages(in: cid, trigger: "retained_recovery")
                            completion()
                        }
                        return
                    }
                    if self.resyncCoordinator.isDegradedNeedsUserRetry(cid: cid.rawValue)
                        || error is ExternalJoinResyncBudgetExhaustedError
                        || (error as? ExternalJoinResyncCooldownError)?.isDegradedNeedsUserRetry == true {
                        self.setReadiness(.degradedNeedsUserRetry, for: cid.rawValue)
                    }
                    completion()
                }
            }
            if isNonOperational && currentLocalEpoch >= UInt64(state.currentEpoch) {
                finishRecovery()
                return
            }
            let epochZeroCursor = ScopeSyncCursorPayload(createdAt: "1970-01-01T00:00:00.000000Z", eventId: Self.zeroEventId)
            let savedCursor: ScopeSyncCursorPayload? = self.mlsClient.userId.flatMap { accountId in
                try? self.durableInboxStore.applyCursor(accountId: accountId, scopeCid: cid.rawValue)
            }
            let startCursor = (savedCursor != nil && savedCursor!.isStrictlyAfter(epochZeroCursor))
                ? savedCursor!
                : epochZeroCursor
            self.replayRetainedCommits(cid: cid, generation: state.groupGeneration,
                targetEpoch: state.currentEpoch,
                cursor: startCursor,
                pagesRemaining: startCursor == epochZeroCursor ? 100 : 50) { [weak self] outcome in
                    guard let self else { return }
                    let localEpoch = (try? self.mlsClient.loadGroup(with: cid.rawValue).epoch()) ?? 0
                    if outcome == .historyGap,
                       startCursor != epochZeroCursor,
                       !self.hasRetainedReplayBlock(cid.rawValue),
                       localEpoch < UInt64(state.currentEpoch) {
                        self.replayRetainedCommits(cid: cid, generation: state.groupGeneration,
                            targetEpoch: state.currentEpoch,
                            cursor: epochZeroCursor,
                            pagesRemaining: 100) { [weak self] fallbackOutcome in
                                guard let self else { return }
                                let fallbackEpoch = (try? self.mlsClient.loadGroup(with: cid.rawValue).epoch()) ?? 0
                                if fallbackOutcome == .historyGap, fallbackEpoch < UInt64(state.currentEpoch) {
                                    self.setRetainedReplayBlock(cid.rawValue, blocked: true)
                                }
                                finishRecovery()
                            }
                        return
                    }
                    if outcome == .historyGap,
                       startCursor == epochZeroCursor,
                       localEpoch < UInt64(state.currentEpoch) {
                        self.setRetainedReplayBlock(cid.rawValue, blocked: true)
                    }
                    finishRecovery()
                }
        }
    }

    private func replayRetainedCommits(
        cid: ChannelId, generation: Int, targetEpoch: Int,
        cursor: ScopeSyncCursorPayload, pagesRemaining: Int, completion: @escaping (RetainedReplayOutcome) -> Void
    ) {
        guard let accountId = mlsClient.userId else { completion(.transientFailure); return }
        guard pagesRemaining > 0 else {
            log.warning("[MLS] retained_recovery result=history_gap", subsystems: .mls)
            completion(.historyGap)
            return
        }
        let (replayEndpoint, replayTelemetryCtx, replaySpan) = makeTelemetrySyncEndpoint(
            cursors: [cid.rawValue: cursor],
            limit: 100,
            trigger: .channelGap
        )
        let handleReplayResult: (Result<E2eSyncPayload, Error>) -> Void = { [weak self] result in
            guard let self else {
                replayTelemetryCtx?.handle.finish(result: .cancelled, returnedEvents: 0)
                replaySpan?.end()
                return
            }
            switch result {
            case .failure(let error):
                replayTelemetryCtx?.handle.finish(
                    result: SyncStartupTelemetry.isCancellationError(error) ? .cancelled : .error,
                    returnedEvents: 0,
                    httpStatus: replayTelemetryCtx?.observedHttpStatus ?? SyncStartupTelemetry.extractHttpStatusCode(from: error)
                )
                replaySpan?.end()
                completion(.transientFailure)
                return
            case .success(let payload):
                let returnedEvents = SyncStartupTelemetry.returnedEventsCount(from: payload)
                guard let page = payload.channels[cid.rawValue] else {
                    replayTelemetryCtx?.handle.finish(
                        result: .success,
                        returnedEvents: returnedEvents,
                        httpStatus: replayTelemetryCtx?.observedHttpStatus
                    )
                    replaySpan?.end()
                    log.warning("[MLS] retained_recovery result=history_gap", subsystems: .mls)
                    completion(.historyGap)
                    return
                }
                self.finishReplayRetainedCommitsPage(
                    page,
                    cid: cid,
                    accountId: accountId,
                    generation: generation,
                    targetEpoch: targetEpoch,
                    cursor: cursor,
                    pagesRemaining: pagesRemaining,
                    returnedEvents: returnedEvents,
                    replayTelemetryCtx: replayTelemetryCtx,
                    replaySpan: replaySpan,
                    completion: completion
                )
            }
        }
        if unifiedSyncSchedulerEnabled {
            let isForeground = isForegroundScope(cid.rawValue)
            let request = SyncJobRequest(
                syncKind: .e2eeScopeSync,
                trigger: .channelGap,
                priority: UnifiedSyncScheduler.priority(for: .channelGap, isForeground: isForeground),
                scopes: [cid.rawValue],
                cursorKey: "\(cursor.createdAt)|\(cursor.eventId)",
                scopeCursors: [cid.rawValue: cursor],
                batchable: false,
                isForeground: isForeground
            )
            let scheduler = unifiedSyncScheduler
            Task { [weak self] in
                guard let self else {
                    handleReplayResult(.failure(UnifiedSyncSchedulerError.sessionCancelled(reason: "deallocated", epoch: 0)))
                    return
                }
                do {
                    let outcome = try await scheduler.schedule(request) { ctx in
                        replayTelemetryCtx?.handle.setQueueWaitMs(Double(ctx.queueWaitMs))
                        if ctx.attempt > 0 { replayTelemetryCtx?.handle.setRetryCount(ctx.attempt) }
                        let payload: E2eSyncPayload = try await withCheckedThrowingContinuation { cont in
                            self.apiClient.request(endpoint: replayEndpoint) { res in
                                cont.resume(with: res)
                            }
                        }
                        return SyncExecutionResult(
                            returnedEvents: SyncStartupTelemetry.returnedEventsCount(from: payload),
                            httpStatus: replayTelemetryCtx?.observedHttpStatus ?? 200,
                            hasMore: false,
                            payload: AnySendableBox(payload)
                        )
                    }
                    if let payload = outcome.payload?.typed(as: E2eSyncPayload.self) {
                        handleReplayResult(.success(payload))
                    } else {
                        handleReplayResult(.failure(ClientError.Unexpected("missing_replay_payload")))
                    }
                } catch {
                    handleReplayResult(.failure(error))
                }
            }
        } else {
            apiClient.request(endpoint: replayEndpoint, completion: handleReplayResult)
        }
    }

    private func finishReplayRetainedCommitsPage(
        _ page: E2eSyncChannelPayload,
        cid: ChannelId,
        accountId: String,
        generation: Int,
        targetEpoch: Int,
        cursor: ScopeSyncCursorPayload,
        pagesRemaining: Int,
        returnedEvents: Int,
        replayTelemetryCtx: SyncTelemetryRequestContext?,
        replaySpan: StartupPhaseToken?,
        completion: @escaping (RetainedReplayOutcome) -> Void
    ) {
                let operation = BlockOperation { [weak self] in
                    guard let self else {
                        replayTelemetryCtx?.handle.finish(result: .cancelled, returnedEvents: 0)
                        replaySpan?.end()
                        return
                    }
                    do {
                        for event in page.events {
                            guard case .protocol(let data) = event.event,
                                  data.groupGeneration == generation,
                                  [.commit, .externalCommit].contains(data.type) else { continue }
                            let localEpoch = try self.mlsClient.loadGroup(with: cid.rawValue).epoch()
                            guard data.epoch > Int(localEpoch), data.epoch <= targetEpoch else { continue }
                            guard data.epoch == Int(localEpoch) + 1 else {
                                throw E2eeSyncApplyError.epochMismatch(local: localEpoch, event: data.epoch)
                            }
                            let dbStart = self.syncStartupTelemetry?.nowMs()
                            _ = try self.durableInboxStore.persistPage(accountId: accountId,
                                scopeCid: cid.rawValue, events: [event], hasMore: false, nextCursor: nil)
                            if let dbStart, let now = self.syncStartupTelemetry?.nowMs() {
                                replayTelemetryCtx?.handle.addDbPersistMs(now - dbStart)
                            }
                            let cryptoStart = self.syncStartupTelemetry?.nowMs()
                            _ = try self.processSingleE2eSyncEvent(event, accountId: accountId,
                                cid: cid, cidString: cid.rawValue)
                            if let cryptoStart, let now = self.syncStartupTelemetry?.nowMs() {
                                replayTelemetryCtx?.handle.addCryptoApplyMs(now - cryptoStart)
                            }
                            let markStart = self.syncStartupTelemetry?.nowMs()
                            try self.durableInboxStore.markRecoveredCommitApplied(accountId: accountId,
                                scopeCid: cid.rawValue, eventId: event.eventId)
                            if let markStart, let now = self.syncStartupTelemetry?.nowMs() {
                                replayTelemetryCtx?.handle.addDbPersistMs(now - markStart)
                            }
                        }
                        replayTelemetryCtx?.handle.finish(
                            result: .success,
                            returnedEvents: returnedEvents,
                            httpStatus: replayTelemetryCtx?.observedHttpStatus
                        )
                        replaySpan?.end()
                        let localEpoch = try self.mlsClient.loadGroup(with: cid.rawValue).epoch()
                        if localEpoch >= UInt64(targetEpoch) {
                            log.info("[MLS] retained_recovery result=caught_up", subsystems: .mls)
                            self.scheduleDurableDrain(cid: cid, cidString: cid.rawValue, resetProtocolBlock: true)
                            self.afterBootstrapDurableTurns(cid) {
                                completion(.caughtUp)
                            }
                        } else if page.hasMore, let next = page.nextCursor, next.isStrictlyAfter(cursor),
                                  (!page.events.isEmpty || page.filteredCursorSafe) {
                            self.replayRetainedCommits(cid: cid, generation: generation, targetEpoch: targetEpoch,
                                cursor: next, pagesRemaining: pagesRemaining - 1, completion: completion)
                        } else {
                            log.warning("[MLS] retained_recovery result=history_gap", subsystems: .mls)
                            completion(.historyGap)
                        }
                    } catch {
                        replayTelemetryCtx?.handle.finish(
                            result: .error,
                            returnedEvents: returnedEvents,
                            httpStatus: replayTelemetryCtx?.observedHttpStatus
                        )
                        replaySpan?.end()
                        if error is MlsError || error is E2eeSyncApplyError {
                            self.setRetainedReplayBlock(cid.rawValue, blocked: true)
                            log.error("[MLS] retained_recovery result=blocked " + PrivacySafeLogMetadata.errorFields(error), subsystems: .mls)
                            completion(.blocked)
                        } else {
                            log.error("[MLS] retained_recovery result=failed " + PrivacySafeLogMetadata.errorFields(error), subsystems: .mls)
                            completion(.transientFailure)
                        }
                    }
                }
                self.enqueueGroupOperation(operation, cidString: cid.rawValue)
    }

    private func enqueueBootstrap(for cid: ChannelId) {
        let shouldStart = bootstrapQueue.enqueue(cid)
        if shouldStart { runNextBootstrap() }
    }

    private func enqueueAcceptedMembership(for cid: ChannelId) {
        guard bootstrapQueue.takeLocalAccept(cid) else {
            enqueueBootstrap(for: cid)
            return
        }
        let owner = sessionProgress.owner
        syncThrottleQueue.async { [weak self] in
            guard let self, self.sessionProgress.owns(owner) else { return }
            if self.bootstrapQueue.beginForegroundInvitation(cid) {
                self.startBootstrap(cid)
            } else if self.bootstrapQueue.enqueuePriority(cid) {
                self.runNextBootstrap()
            }
        }
    }

    private func recoveryControlOwner() throws -> (String, String, String, Identity) {
        guard let user = mlsClient.userId, let device = mlsClient.currentDeviceId,
              let identity = mlsClient.identity else { throw ClientError.MlsNoIdentityError() }
        let signer = SHA256.hash(data: identity.signaturePublicKey()).map { String(format: "%02x", $0) }.joined()
        return (user, device, signer, identity)
    }

    private func observeRecoveryControl(_ state: MlsGenerationStatePayload, cid: ChannelId) throws -> MlsRecoveryControlCheckpoint? {
        guard let control = state.recoveryControl else { return nil }
        return try performMlsMutation(cidString: cid.rawValue) {
            guard state.isValidIdentity(installedGeneration: 0) else { throw MlsRecoveryControlError.invalidMetadata }
            let (user, device, signer, identity) = try self.recoveryControlOwner()
            let record = MlsRecoveryControlCheckpoint(userId: user, deviceId: device, signerSha256: signer,
                cid: cid.rawValue, generation: UInt64(state.groupGeneration), groupId: state.groupId.map { Data($0) }, control: control)
            let selected = try self.mlsClient.recoveryControlStore().observe(record) {
                guard self.mlsClient.userId == user, self.mlsClient.currentDeviceId == device,
                      self.mlsClient.identity === identity else { throw ClientError.Unexpected("mls_control_owner_changed") }
            }
            guard selected.generation == record.generation, selected.control == record.control else {
                throw ClientError.Unexpected("mls_control_observation_stale")
            }
            return selected
        }
    }

    private func installedRecoveryControl(cid: String) throws -> MlsRecoveryControlCheckpoint? {
        try performMlsMutation(cidString: cid) {
            let (user, device, signer, _) = try self.recoveryControlOwner()
            return try self.mlsClient.recoveryControlStore().load(userId: user, deviceId: device, signerSha256: signer, cid: cid)
        }
    }

    private func recoveryControlAllowsReady(cid: String) -> Bool {
        do {
            guard let control = try installedRecoveryControl(cid: cid) else { return false }
            let marker = mlsClient.loadGenerationMarker(cid: cid)
            return control.control.action != .manualInterventionRequired
                && control.generation == (marker?.generation ?? 0)
                && (control.generation == 0 || control.groupId == marker?.groupId)
        } catch { return false }
    }

    private func runNextBootstrap() {
        let owner = sessionProgress.owner
        // Metadata/cache callbacks may complete synchronously. Continue on the
        // existing session lane instead of recursing once per prepared scope.
        syncThrottleQueue.async { [weak self] in
            guard let self, self.sessionProgress.owns(owner) else { return }
            self.runNextBootstrapTurn()
        }
    }

    private func runNextBootstrapTurn() {
        let point = bootstrapQueue.takeSyncBatch(pointOnly: true)
        if !point.isEmpty { runBootstrapBatchSync(point, sessionBatch: false); return }
        guard let cid = bootstrapQueue.dequeue() else {
            if bootstrapQueue.takeFullSyncRequest() {
                runBootstrapBatchSync(bootstrapQueue.takeSyncBatch(limit: Int.max), full: true)
                return
            }
            let batch = bootstrapQueue.takeSyncBatch()
            if !batch.isEmpty { runBootstrapBatchSync(batch) }
            return
        }
        startBootstrap(cid)
    }

    private func startBootstrap(_ cid: ChannelId) {
        let workStarted = ProcessInfo.processInfo.systemUptime
        readinessLock.lock(); bootstrapStartedAt[cid.rawValue] = workStarted; readinessLock.unlock()
        let alias = SHA256.hash(data: Data(cid.rawValue.utf8)).map { String(format: "%02x", $0) }.joined()
        log.info("session_bootstrap scope_sha256=\(alias) stage=started result=pending elapsed_ms=0", subsystems: .mls)

        let trace = E2eeJoinTrace.Context(cid: cid.rawValue)
        trace.info(
            stage: "bootstrap_started",
            source: "bootstrap",
            receipt: joinReceiptTraceStatus(for: cid.rawValue),
            readiness: E2eeChannelReadiness.syncing.rawValue,
            groupLoaded: mlsClient.isGroupLoaded(cid: cid.rawValue)
        )
        setReadiness(.syncing, for: cid.rawValue)
        let progressOwner = sessionProgress.owner
        let ownerIdentity = mlsClient.identity
        let ownerUser = mlsClient.userId
        let ownerDevice = mlsClient.currentDeviceId
        let principal = RebootstrapPrincipalContext(
            progressOwner: progressOwner,
            identity: ownerIdentity,
            userId: ownerUser,
            deviceId: ownerDevice
        )
        apiClient.request(endpoint: .mlsGeneration(cid: cid)) { [weak self] result in
            guard let self, self.isRebootstrapPrincipalActive(principal) else { return }
            switch result {
            case .success(let state):
                guard state.capability.protocolVersion
                        == MlsRebootstrapCapabilityPayload.currentProtocolVersion,
                      state.capability.repairTimeoutSeconds == 15 * 60 else {
                    self.finishBootstrap(cid: cid, state: .clientUpgradeRequired)
                    return
                }
                do {
                    let control = try self.observeRecoveryControl(state, cid: cid)
                    if control?.control.action == .manualInterventionRequired {
                        self.finishBootstrap(cid: cid, state: .manualInterventionRequired)
                        return
                    }
                } catch {
                    self.finishBootstrap(cid: cid, state: .infrastructureRetryable)
                    return
                }
                if self.isTerminalDeviceUnauthorized(cid: cid.rawValue) {
                    self.finishBootstrap(cid: cid, state: .manualInterventionRequired)
                    return
                }
                if let checkpoint = self.loadMlsRebootstrapCheckpoint(cid: cid.rawValue) {
                    self.setReadiness(.rebootstrapping, for: cid.rawValue)
                    self.reconcileMlsRebootstrapCheckpoint(
                        checkpoint,
                        cid: cid,
                        trace: trace,
                        retryCompleteIfMissing: true,
                        principal: principal
                    )
                    return
                }
                let localGeneration = Int(
                    self.mlsClient.loadGenerationMarker(cid: cid.rawValue)?.generation ?? 0
                )
                guard state.isValidIdentity(installedGeneration: localGeneration) else {
                    self.finishBootstrap(cid: cid, state: .infrastructureRetryable)
                    return
                }
                if state.groupGeneration >= 0 {
                    self.recordAuthoritativeGroupGeneration(UInt64(state.groupGeneration), for: cid.rawValue)
                }
                if state.requiresAuthoritativeJoin(
                    installedGeneration: localGeneration,
                    groupLoaded: self.mlsClient.isGroupLoaded(cid: cid.rawValue)
                ) {
                    // An offline reset or accepted-invite recipient may already have a valid
                    // Welcome matching `state.groupGeneration`. Reconcile an existing pending
                    // candidate first; otherwise fetch & drain Welcomes matching the authoritative
                    // generation before falling back to External Join (`B04`).
                    let finalizeAuthoritativeJoin: () -> Void = { [weak self] in
                        guard let self, self.isRebootstrapPrincipalActive(principal) else { return }
                        self.afterBootstrapDurableTurns(cid) { [weak self] in
                            guard let self, self.isRebootstrapPrincipalActive(principal) else { return }
                            let marker = self.mlsClient.loadGenerationMarker(cid: cid.rawValue)
                            if marker?.generation == UInt64(state.groupGeneration),
                               marker?.groupId == state.groupId.map({ Data($0) }),
                               self.mlsClient.isGroupLoaded(cid: cid.rawValue),
                               !self.mlsClient.hasNonOperationalGroup(cid: cid.rawValue) {
                                self.prepareBootstrapBatchSync(cid)
                            } else {
                                self.externalJoinAuthoritativeGeneration(cid: cid, trace: trace)
                            }
                        }
                    }
                    if self.mlsClient.loadPendingGenerationJoin(cid: cid.rawValue) != nil {
                        self.externalJoinAuthoritativeGeneration(cid: cid, trace: trace)
                    } else if let ownerUser,
                              !self.mlsClient.isGroupLoaded(cid: cid.rawValue),
                              (self.bootstrapQueue.needsInvitationSync(cid)
                                || self.membershipMayHaveBeenAcceptedOffline(cid, accountId: ownerUser)) {
                        self.bootstrapQueue.requireInvitationSync(cid)
                        self.fetchInvitationWelcomeBeforeAdmission(
                            cid: cid,
                            trace: trace,
                            onSynced: finalizeAuthoritativeJoin
                        )
                    } else {
                        finalizeAuthoritativeJoin()
                    }
                    return
                }
                if self.mlsClient.isGroupLoaded(cid: cid.rawValue),
                   !self.mlsClient.hasNonOperationalGroup(cid: cid.rawValue),
                   !self.hasLocalJoinReceipt(for: cid.rawValue) {
                    self.prepareBootstrapBatchSync(cid)
                    return
                }
                if state.state == .eligible, state.capability.automaticEnabled {
                    if self.mlsClient.isGroupLoaded(cid: cid.rawValue) {
                        self.repairGroupInfoBeforeRebootstrap(cid: cid, trace: trace)
                    } else {
                        self.beginMlsRebootstrap(cid: cid, state: state, trace: trace, principal: principal)
                    }
                    return
                }
                if [.repairing, .preparing].contains(state.state),
                   !self.mlsClient.isGroupLoaded(cid: cid.rawValue) {
                    self.finishBootstrap(cid: cid, state: .waitingForRepair)
                    return
                }
                if [.upgradeRequired, .incompatibleServerClient].contains(state.state) {
                    self.finishBootstrap(cid: cid, state: .clientUpgradeRequired)
                    return
                }
                if state.state == .activated {
                    self.removeMlsRebootstrapClaimIntent(cid: cid.rawValue)
                }
                let invitationSyncAlreadyCompleted = self.bootstrapQueue.takeCompletedInvitationSyncForRecovery(cid)
                self.continueBootstrapAfterGenerationDiscovery(
                    cid: cid,
                    trace: trace,
                    invitationSyncCompleted: invitationSyncAlreadyCompleted
                )
            case .failure(let error):
                self.finishBootstrap(
                    cid: cid,
                    state: E2eeMlsRebootstrapFailureClassifier.readiness(for: error)
                )
            }
        }
    }

    private func continueBootstrapAfterGenerationDiscovery(
        cid: ChannelId,
        trace: E2eeJoinTrace.Context,
        invitationSyncCompleted: Bool = false
    ) {
        // Drain a retained Welcome before deciding if an accepted invitation needs a fetch.
        replayDurablePendingEvents(scopeCids: [cid.rawValue])
        afterBootstrapDurableTurns(cid) { [weak self] in
            guard let self else { return }
            let groupLoaded = self.mlsClient.isGroupLoaded(cid: cid.rawValue)
            let hasReceipt = self.hasLocalJoinReceipt(for: cid.rawValue)
            let retainedGroupIsNonOperational = self.mlsClient.hasNonOperationalGroup(cid: cid.rawValue)
            trace.info(
                stage: "bootstrap_presync_finished",
                source: "bootstrap",
                result: groupLoaded && !retainedGroupIsNonOperational && !hasReceipt ? "group_ready" : "join_required",
                receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                groupLoaded: groupLoaded
            )
            if groupLoaded, !retainedGroupIsNonOperational, !hasReceipt {
                self.prepareBootstrapBatchSync(cid)
                return
            }

            guard let accountId = self.mlsClient.userId else {
                self.finishBootstrap(cid: cid, state: .needsRetry)
                return
            }
            let hasTypedPrerequisite: Bool
            do {
                hasTypedPrerequisite = try self.durableInboxStore
                    .hasNoMatchingKeyPackageJoinPrerequisite(
                        accountId: accountId,
                        scopeCid: cid.rawValue
                    )
            } catch {
                log.error(
                    "[E2E] state=external_join_blocked reason=join_prerequisite_unavailable",
                    subsystems: .mls
                )
                self.finishBootstrap(cid: cid, state: .needsRetry)
                return
            }
            if !invitationSyncCompleted, !groupLoaded, !hasReceipt, !hasTypedPrerequisite,
               self.mlsClient.loadPendingGenerationJoin(cid: cid.rawValue) == nil,
               self.bootstrapQueue.needsInvitationSync(cid)
                   || self.membershipMayHaveBeenAcceptedOffline(cid, accountId: accountId) {
                self.bootstrapQueue.requireInvitationSync(cid)
                self.fetchInvitationWelcomeBeforeAdmission(cid: cid, trace: trace)
                return
            }
            guard self.mlsRolloutControls.partialWelcomeFallbackEnabled else {
                self.emitMlsRolloutMetric(.init(name: .externalJoinFallback, outcome: .disabled, reason: .rolloutDisabled))
                self.finishBootstrap(cid: cid, state: .needsRetry)
                return
            }
            let reason: E2eeMlsRolloutMetricReason = hasTypedPrerequisite && !retainedGroupIsNonOperational
                ? .noMatchingKeyPackage : .activeMemberRecovery

            trace.info(
                stage: "external_join_selected",
                source: "bootstrap",
                receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                readiness: E2eeChannelReadiness.joining.rawValue,
                groupLoaded: groupLoaded
            )
            self.setReadiness(.joining, for: cid.rawValue)
            self.emitMlsRolloutMetric(
                .init(
                    name: .externalJoinFallback,
                    outcome: .attempt,
                    reason: reason
                )
            )
            self.externalJoinChannel(
                cid: cid,
                requiresActiveMemberRecovery: retainedGroupIsNonOperational || !hasTypedPrerequisite,
                replaceRetainedGroup: retainedGroupIsNonOperational
            ) { [weak self] error in
                guard let self else { return }
                if let error {
                    self.emitMlsRolloutMetric(
                        .init(
                            name: .externalJoinFallback,
                            outcome: .failure,
                            reason: reason
                        )
                    )
                    trace.failure(
                        stage: "external_join_failed",
                        source: "bootstrap",
                        error: error,
                        receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                        groupLoaded: self.mlsClient.isGroupLoaded(cid: cid.rawValue)
                    )
                    log.error(
                        "[E2E] state=external_join_failed \(PrivacySafeLogMetadata.errorFields(error))",
                        subsystems: .mls
                    )
                    let failureState: E2eeChannelReadiness
                    if self.resyncCoordinator.isDegradedNeedsUserRetry(cid: cid.rawValue)
                        || error is ExternalJoinResyncBudgetExhaustedError
                        || (error as? ExternalJoinResyncCooldownError)?.isDegradedNeedsUserRetry == true {
                        failureState = .degradedNeedsUserRetry
                    } else if error is ExternalJoinResyncCooldownError {
                        failureState = .infrastructureRetryable
                    } else {
                        failureState = .failed
                    }
                    self.finishBootstrap(cid: cid, state: failureState)
                    return
                }
                self.emitMlsRolloutMetric(
                    .init(
                        name: .externalJoinFallback,
                        outcome: .success,
                        reason: reason
                    )
                )
                trace.info(
                    stage: "external_join_finished",
                    source: "bootstrap",
                    result: "post_sync_required",
                    receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                    readiness: E2eeChannelReadiness.syncing.rawValue,
                    groupLoaded: self.mlsClient.isGroupLoaded(cid: cid.rawValue)
                )
                self.setReadiness(.syncing, for: cid.rawValue)
                self.prepareBootstrapBatchSync(cid)
            }
        }
    }

    private func membershipMayHaveBeenAcceptedOffline(_ cid: ChannelId, accountId: String) -> Bool {
        guard cid.type == .team || cid.type == .topic || cid.type == .messaging else { return false }
        let deviceLoginTime = loginTime
        return e2eReadContext.performAndWait {
            guard let membership = ChannelDTO.load(cid: cid, context: e2eReadContext)?.membership,
                  membership.user.userId == accountId, membership.isJoined,
                  !membership.isBanned, !membership.isBlocked else { return false }
            if membership.inviteAcceptedAt != nil { return true }
            guard let created = membership.memberCreatedAt?.bridgeDate else { return false }
            // A channel created (or directly joined as owner/DM participant) on another
            // device after this device logged in emits a Welcome targeting this device's
            // uploaded KeyPackages even when inviteAcceptedAt is nil and updated == created.
            if let deviceLoginTime, created >= deviceLoginTime.addingTimeInterval(-60) {
                return true
            }
            guard let updated = membership.memberUpdatedAt?.bridgeDate else { return false }
            // Bellboy updates the joined role and updated_at on Accept, keeping created_at.
            // Other membership edits can also update it, so use it only to fetch the
            // authoritative Welcome before attempting active-member recovery.
            return updated > created
        }
    }

    private func fetchInvitationWelcomeBeforeAdmission(
        cid: ChannelId,
        trace: E2eeJoinTrace.Context,
        onSynced: (() -> Void)? = nil
    ) {
        let owner = sessionProgress.owner
        let scope = cid.rawValue
        let scopes: Set<String> = [scope]
        guard observedScopeMembership(scope) == true,
              let invitationDate = syncMembershipDates(scopes)[scope] else {
            finishBootstrap(cid: cid, state: .needsRetry)
            return
        }
        let invitationTrigger: SyncTelemetryTrigger = activePrioritySyncCid(in: scopes) != nil
            ? .channelOpen
            : (syncStartupTelemetry?.startupSyncTrigger() ?? .coldLogin)
        performE2eChannelSync(cids: scopes, telemetryTrigger: invitationTrigger) { [weak self] in
            guard let self, self.sessionProgress.owns(owner) else { return }
            guard self.observedScopeMembership(scope) == true,
                  self.syncMembershipDates(scopes)[scope] == invitationDate,
                  !self.isScopeBlocked(scope) else {
                self.finishBootstrap(cid: cid, state: .needsRetry)
                return
            }
            guard self.hasVerifiedLiveSync(scope) else {
                self.finishBootstrap(cid: cid, state: .infrastructureRetryable)
                return
            }
            self.bootstrapQueue.completeInvitationSync(cid)
            if let onSynced {
                onSynced()
            } else {
                self.continueBootstrapAfterGenerationDiscovery(cid: cid, trace: trace, invitationSyncCompleted: true)
            }
        }
    }

    private func externalJoinAuthoritativeGeneration(
        cid: ChannelId,
        trace: E2eeJoinTrace.Context
    ) {
        setReadiness(.joining, for: cid.rawValue)
        externalJoinChannel(cid: cid) { [weak self] error in
            guard let self else { return }
            if let error {
                trace.failure(
                    stage: "generation_external_join_failed",
                    source: "generation_state",
                    error: error,
                    groupLoaded: self.mlsClient.isGroupLoaded(cid: cid.rawValue)
                )
                self.finishBootstrap(
                    cid: cid,
                    state: E2eeMlsRebootstrapFailureClassifier.readiness(for: error)
                )
                return
            }
            self.prepareBootstrapBatchSync(cid)
        }
    }

    private func repairGroupInfoBeforeRebootstrap(
        cid: ChannelId,
        trace: E2eeJoinTrace.Context
    ) {
        do {
            let (groupInfo, epoch) = try performMlsMutation(cidString: cid.rawValue) {
                let group = try self.mlsClient.loadGroup(with: cid.rawValue)
                return (try self.mlsClient.exportGroupInfo(of: group), group.epoch())
            }
            uploadGroupInfo(in: cid, groupInfo: groupInfo, epoch: Int(epoch)) { [weak self] error in
                guard let self else { return }
                if let error {
                    trace.failure(
                        stage: "generation_repair_failed",
                        source: "generation_state",
                        error: error,
                        groupLoaded: true
                    )
                    self.finishBootstrap(cid: cid, state: .infrastructureRetryable)
                } else {
                    self.continueBootstrapAfterGenerationDiscovery(cid: cid, trace: trace)
                }
            }
        } catch {
            trace.failure(
                stage: "generation_repair_export_failed",
                source: "generation_state",
                error: error,
                groupLoaded: true
            )
            finishBootstrap(cid: cid, state: .infrastructureRetryable)
        }
    }

    /// Immutable principal context captured at rebootstrap operation entry (`B02-IOS-08`).
    /// Prevents delayed claim/complete/receipt callbacks after an account or device switch from
    /// fencing the replacement principal or mutating replacement-session readiness.
    private struct RebootstrapPrincipalContext {
        let progressOwner: UUID
        let identity: Identity?
        let userId: String?
        let deviceId: String?
    }

    private func captureRebootstrapPrincipal() -> RebootstrapPrincipalContext {
        RebootstrapPrincipalContext(
            progressOwner: sessionProgress.owner,
            identity: mlsClient.identity,
            userId: mlsClient.userId,
            deviceId: mlsClient.currentDeviceId
        )
    }

    private func isRebootstrapPrincipalActive(_ principal: RebootstrapPrincipalContext) -> Bool {
        sessionProgress.owns(principal.progressOwner)
            && mlsClient.identity === principal.identity
            && mlsClient.userId == principal.userId
            && mlsClient.currentDeviceId == principal.deviceId
    }

    private func beginMlsRebootstrap(
        cid: ChannelId,
        state: MlsGenerationStatePayload,
        trace: E2eeJoinTrace.Context,
        principal: RebootstrapPrincipalContext? = nil
    ) {
        let principal = principal ?? captureRebootstrapPrincipal()
        guard isRebootstrapPrincipalActive(principal) else { return }
        if isTerminalDeviceUnauthorized(cid: cid.rawValue) {
            finishBootstrap(cid: cid, state: .manualInterventionRequired)
            return
        }
        setReadiness(.rebootstrapping, for: cid.rawValue)
        if let checkpoint = loadMlsRebootstrapCheckpoint(cid: cid.rawValue) {
            reconcileMlsRebootstrapCheckpoint(
                checkpoint,
                cid: cid,
                trace: trace,
                retryCompleteIfMissing: true,
                principal: principal
            )
            return
        }
        let operationKey: String
        if let intent = loadMlsRebootstrapClaimIntent(cid: cid.rawValue),
           intent.matches(cid: cid.rawValue, state: state) {
            operationKey = intent.operationKey
        } else {
            removeMlsRebootstrapClaimIntent(cid: cid.rawValue)
            let intent = E2eeMlsRebootstrapClaimIntent(
                cid: cid.rawValue,
                operationKey: UUID().uuidString.lowercased(),
                expectedGeneration: state.groupGeneration,
                expectedEpoch: state.currentEpoch,
                protocolVersion: MlsRebootstrapCapabilityPayload.currentProtocolVersion
            )
            do {
                try saveMlsRebootstrapClaimIntent(intent)
                operationKey = intent.operationKey
            } catch {
                trace.failure(
                    stage: "rebootstrap_claim_intent_failed",
                    source: "generation_state",
                    error: error,
                    groupLoaded: false
                )
                finishBootstrap(cid: cid, state: .infrastructureRetryable)
                return
            }
        }
        let request = ClaimMlsRebootstrapRequestBody(
            operationKey: operationKey,
            expectedGeneration: state.groupGeneration,
            expectedEpoch: state.currentEpoch,
            protocolVersion: MlsRebootstrapCapabilityPayload.currentProtocolVersion
        )
        apiClient.request(endpoint: .claimMlsRebootstrap(cid: cid, body: request)) {
            [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let claim):
                guard self.isRebootstrapPrincipalActive(principal) else { return }
                guard claim.operationKey == operationKey,
                      claim.expectedGeneration == state.groupGeneration,
                      claim.expectedEpoch == state.currentEpoch,
                      claim.nextGeneration == state.groupGeneration + 1,
                      claim.state == .preparing else {
                    self.finishBootstrap(cid: cid, state: .infrastructureRetryable)
                    return
                }
                self.prepareAndCompleteMlsRebootstrap(
                    cid: cid,
                    claim: claim,
                    capability: state.capability,
                    trace: trace,
                    principal: principal
                )
            case .failure(let error):
                trace.failure(
                    stage: "rebootstrap_claim_failed",
                    source: "generation_state",
                    error: error,
                    groupLoaded: false
                )
                if E2eeMlsRebootstrapFailureClassifier.isMlsDeviceUnauthorized(error) {
                    // B02-IOS-08: Fence STRICTLY the originating principal, NEVER the replacement!
                    self.terminalDeviceUnauthorizedStore.mark(
                        userId: principal.userId,
                        deviceId: principal.deviceId,
                        cid: cid.rawValue,
                        operationId: nil
                    )
                }
                guard self.isRebootstrapPrincipalActive(principal) else { return }
                self.finishBootstrap(
                    cid: cid,
                    state: E2eeMlsRebootstrapFailureClassifier.readiness(for: error)
                )
            }
        }
    }

    private func prepareAndCompleteMlsRebootstrap(
        cid: ChannelId,
        claim: MlsRebootstrapClaimPayload,
        capability: MlsRebootstrapCapabilityPayload,
        trace: E2eeJoinTrace.Context,
        principal: RebootstrapPrincipalContext
    ) {
        guard isRebootstrapPrincipalActive(principal) else { return }
        do {
            var selected = Array(
                claim.recipientKeyPackages.prefix(capability.maxWelcomeRecipients)
            )
            var candidate: MlsRebootstrapCandidate
            while true {
                let candidateId = UUID().uuidString.lowercased()
                let groupId = randomMlsGroupId()
                candidate = try performMlsMutation(cidString: cid.rawValue) {
                    guard self.isRebootstrapPrincipalActive(principal) else {
                        throw ClientError.Unexpected("mls_rebootstrap_principal_changed")
                    }
                    return try self.mlsClient.prepareRebootstrapCandidate(
                        operationId: candidateId,
                        groupId: groupId,
                        keyPackages: selected.map { Data($0.keyPackage) }
                    )
                }
                let withinLimits = candidate.groupInfo.count <= capability.maxGroupInfoBytes
                    && candidate.ratchetTree.count <= capability.maxRatchetTreeBytes
                    && (candidate.welcome?.count ?? 0) <= capability.maxWelcomeBytes
                if withinLimits { break }
                try mlsClient.removeRebootstrapCandidate(at: candidate.providerPath)
                guard !selected.isEmpty else {
                    throw ClientError.Unexpected(
                        "MLS rebootstrap public artifacts exceed negotiated limits."
                    )
                }
                selected.removeLast(max(1, selected.count / 4))
            }
            guard isRebootstrapPrincipalActive(principal) else { return }
            let body = CompleteMlsRebootstrapRequestBody(
                operationId: claim.operationId,
                operationKey: claim.operationKey,
                leaseToken: claim.leaseToken,
                expectedGeneration: claim.expectedGeneration,
                expectedEpoch: claim.expectedEpoch,
                newGeneration: claim.nextGeneration,
                newEpoch: Int(candidate.epoch),
                membershipVersion: claim.membershipVersion,
                groupId: candidate.groupId.uint8Array,
                groupInfo: candidate.groupInfo.uint8Array,
                ratchetTree: candidate.ratchetTree.uint8Array,
                welcome: candidate.welcome?.uint8Array,
                recipients: selected.map {
                    .init(
                        userId: $0.userId,
                        deviceId: $0.deviceId,
                        keyPackageId: $0.keyPackageId
                    )
                }
            )
            let checkpoint = E2eeMlsRebootstrapCheckpoint(
                cid: cid.rawValue,
                providerPath: candidate.providerPath,
                completeBody: body
            )
            try saveMlsRebootstrapCheckpoint(checkpoint)
            removeMlsRebootstrapClaimIntent(cid: cid.rawValue)
            completeMlsRebootstrap(
                checkpoint,
                candidate: candidate,
                cid: cid,
                trace: trace,
                principal: principal
            )
        } catch {
            trace.failure(
                stage: "rebootstrap_preparation_failed",
                source: "generation_state",
                error: error,
                groupLoaded: false
            )
            guard isRebootstrapPrincipalActive(principal) else { return }
            finishBootstrap(cid: cid, state: .infrastructureRetryable)
        }
    }

    private func completeMlsRebootstrap(
        _ checkpoint: E2eeMlsRebootstrapCheckpoint,
        candidate: MlsRebootstrapCandidate,
        cid: ChannelId,
        trace: E2eeJoinTrace.Context,
        principal: RebootstrapPrincipalContext
    ) {
        guard isRebootstrapPrincipalActive(principal) else { return }
        apiClient.request(
            endpoint: .completeMlsRebootstrap(cid: cid, body: checkpoint.completeBody)
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let receipt):
                guard self.isRebootstrapPrincipalActive(principal) else { return }
                self.applyMlsRebootstrapReceipt(
                    receipt,
                    checkpoint: checkpoint,
                    candidate: candidate,
                    cid: cid,
                    trace: trace,
                    principal: principal
                )
            case .failure(let error):
                if E2eeMlsRebootstrapFailureClassifier.isMlsDeviceUnauthorized(error) {
                    // B2-42 & B02-IOS-08: Fence STRICTLY the originating principal and reject
                    // stale callbacks before mutating replacement-session readiness!
                    self.terminalDeviceUnauthorizedStore.mark(
                        userId: principal.userId,
                        deviceId: principal.deviceId,
                        cid: cid.rawValue,
                        operationId: checkpoint.completeBody.operationId
                    )
                    guard self.isRebootstrapPrincipalActive(principal) else { return }
                    self.finishBootstrap(cid: cid, state: .manualInterventionRequired)
                    return
                }
                guard self.isRebootstrapPrincipalActive(principal) else { return }
                self.reconcileMlsRebootstrapCheckpoint(
                    checkpoint,
                    cid: cid,
                    trace: trace,
                    retryCompleteIfMissing: false,
                    fallbackError: error,
                    principal: principal
                )
            }
        }
    }

    private func reconcileMlsRebootstrapCheckpoint(
        _ checkpoint: E2eeMlsRebootstrapCheckpoint,
        cid: ChannelId,
        trace: E2eeJoinTrace.Context,
        retryCompleteIfMissing: Bool,
        fallbackError: Error? = nil,
        principal: RebootstrapPrincipalContext? = nil
    ) {
        let principal = principal ?? captureRebootstrapPrincipal()
        guard isRebootstrapPrincipalActive(principal) else { return }
        if isTerminalDeviceUnauthorized(cid: cid.rawValue) {
            finishBootstrap(cid: cid, state: .manualInterventionRequired)
            return
        }
        let receiptSpan = syncStartupTelemetry?.beginStartupPhase(.receipt)
        apiClient.request(
            endpoint: .mlsRebootstrapReceipt(
                cid: cid,
                operationId: checkpoint.completeBody.operationId
            )
        ) { [weak self] result in
            receiptSpan?.end()
            guard let self else { return }
            switch result {
            case .success(let receipt):
                guard self.isRebootstrapPrincipalActive(principal) else { return }
                let candidate = MlsRebootstrapCandidate(
                    providerPath: checkpoint.providerPath,
                    groupId: Data(checkpoint.completeBody.groupId),
                    epoch: UInt64(checkpoint.completeBody.newEpoch),
                    groupInfo: Data(checkpoint.completeBody.groupInfo),
                    ratchetTree: Data(checkpoint.completeBody.ratchetTree),
                    welcome: checkpoint.completeBody.welcome.map { Data($0) }
                )
                self.applyMlsRebootstrapReceipt(
                    receipt,
                    checkpoint: checkpoint,
                    candidate: candidate,
                    cid: cid,
                    trace: trace,
                    principal: principal
                )
            case .failure(let error):
                if E2eeMlsRebootstrapFailureClassifier.isMlsDeviceUnauthorized(error) ||
                    fallbackError.map(E2eeMlsRebootstrapFailureClassifier.isMlsDeviceUnauthorized) == true {
                    // B02-IOS-08: Fence STRICTLY the originating principal!
                    self.terminalDeviceUnauthorizedStore.mark(
                        userId: principal.userId,
                        deviceId: principal.deviceId,
                        cid: cid.rawValue,
                        operationId: checkpoint.completeBody.operationId
                    )
                    guard self.isRebootstrapPrincipalActive(principal) else { return }
                    self.finishBootstrap(cid: cid, state: .manualInterventionRequired)
                    return
                }
                guard self.isRebootstrapPrincipalActive(principal) else { return }
                guard retryCompleteIfMissing else {
                    self.finishBootstrap(
                        cid: cid,
                        state: E2eeMlsRebootstrapFailureClassifier.readiness(
                            for: fallbackError ?? error
                        )
                    )
                    return
                }
                let candidate = MlsRebootstrapCandidate(
                    providerPath: checkpoint.providerPath,
                    groupId: Data(checkpoint.completeBody.groupId),
                    epoch: UInt64(checkpoint.completeBody.newEpoch),
                    groupInfo: Data(checkpoint.completeBody.groupInfo),
                    ratchetTree: Data(checkpoint.completeBody.ratchetTree),
                    welcome: checkpoint.completeBody.welcome.map { Data($0) }
                )
                self.completeMlsRebootstrap(
                    checkpoint,
                    candidate: candidate,
                    cid: cid,
                    trace: trace,
                    principal: principal
                )
            }
        }
    }

    private func applyMlsRebootstrapReceipt(
        _ receipt: MlsRebootstrapReceiptPayload,
        checkpoint: E2eeMlsRebootstrapCheckpoint,
        candidate: MlsRebootstrapCandidate,
        cid: ChannelId,
        trace: E2eeJoinTrace.Context,
        principal: RebootstrapPrincipalContext
    ) {
        guard isRebootstrapPrincipalActive(principal) else { return }
        do {
            switch receipt.state {
            case .activated, .deliveryFailedRetryable:
                guard receipt.operationId == checkpoint.completeBody.operationId,
                      receipt.operationKey == checkpoint.completeBody.operationKey,
                      receipt.expectedGeneration == checkpoint.completeBody.expectedGeneration,
                      receipt.currentGeneration == checkpoint.completeBody.newGeneration,
                      receipt.currentEpoch == checkpoint.completeBody.newEpoch,
                      receipt.groupId == checkpoint.completeBody.groupId else {
                    throw ClientError.Unexpected("MLS rebootstrap receipt binding mismatch.")
                }
                try performMlsMutation(cidString: cid.rawValue) {
                    guard self.isRebootstrapPrincipalActive(principal) else {
                        throw ClientError.Unexpected("mls_rebootstrap_principal_changed")
                    }
                    try self.mlsClient.activateRebootstrapCandidate(
                        cid: cid.rawValue,
                        generation: UInt64(receipt.currentGeneration),
                        operationId: receipt.operationId,
                        candidate: candidate
                    )
                }
                apiClient.request(endpoint: .mlsGeneration(cid: cid)) { [weak self] result in
                    guard let self, self.isRebootstrapPrincipalActive(principal) else { return }
                    do {
                        let state = try result.get()
                        guard let control = try self.observeRecoveryControl(state, cid: cid),
                              control.generation == UInt64(receipt.currentGeneration),
                              control.groupId == receipt.groupId.map({ Data($0) }) else {
                            throw MlsRecoveryControlError.generationBindingConflict
                        }
                        self.removeMlsRebootstrapCheckpoint(cid: cid.rawValue)
                        self.removeMlsRebootstrapClaimIntent(cid: cid.rawValue)
                        if control.control.action == .manualInterventionRequired {
                            self.finishBootstrap(cid: cid, state: .manualInterventionRequired)
                        } else {
                            self.continueBootstrapAfterGenerationDiscovery(cid: cid, trace: trace)
                        }
                    } catch {
                        // Keep installed group and operation checkpoint; next normal wake observes
                        // authority again. A successful receipt never substitutes for that authority.
                        self.finishBootstrap(cid: cid, state: .infrastructureRetryable)
                    }
                }
            case .cancelledRepairWon:
                try mlsClient.removeRebootstrapCandidate(at: checkpoint.providerPath)
                removeMlsRebootstrapCheckpoint(cid: cid.rawValue)
                removeMlsRebootstrapClaimIntent(cid: cid.rawValue)
                continueBootstrapAfterGenerationDiscovery(cid: cid, trace: trace)
            default:
                finishBootstrap(
                    cid: cid,
                    state: receipt.retryable ? .infrastructureRetryable : .clientUpgradeRequired
                )
            }
        } catch {
            trace.failure(
                stage: "rebootstrap_receipt_apply_failed",
                source: "operation_receipt",
                error: error,
                groupLoaded: false
            )
            guard isRebootstrapPrincipalActive(principal) else { return }
            finishBootstrap(cid: cid, state: .infrastructureRetryable)
        }
    }

    private func randomMlsGroupId() -> Data {
        var value = UUID().uuid
        return withUnsafeBytes(of: &value) { Data($0) }
    }

    private func mlsRebootstrapCheckpointKey(cid: String) -> String {
        let accountId = mlsClient.userId ?? "missing-account"
        let accountDigest = SHA256.hash(data: Data(accountId.utf8)).map {
            String(format: "%02x", $0)
        }.joined()
        let cidDigest = SHA256.hash(data: Data(cid.utf8)).map {
            String(format: "%02x", $0)
        }.joined()
        return "ermis_mls_rebootstrap_checkpoint_v1:" + accountDigest + ":" + cidDigest
    }

    private func mlsRebootstrapClaimIntentKey(cid: String) -> String {
        "ermis_mls_rebootstrap_claim_intent_v1:" + mlsRebootstrapCheckpointKey(cid: cid)
    }

    private func loadMlsRebootstrapClaimIntent(cid: String) -> E2eeMlsRebootstrapClaimIntent? {
        guard let data = mlsClient.userDefaults.data(
            forKey: mlsRebootstrapClaimIntentKey(cid: cid)
        ) else { return nil }
        return try? JSONDecoder().decode(E2eeMlsRebootstrapClaimIntent.self, from: data)
    }

    private func saveMlsRebootstrapClaimIntent(
        _ intent: E2eeMlsRebootstrapClaimIntent
    ) throws {
        mlsClient.userDefaults.set(
            try JSONEncoder().encode(intent),
            forKey: mlsRebootstrapClaimIntentKey(cid: intent.cid)
        )
    }

    private func removeMlsRebootstrapClaimIntent(cid: String) {
        mlsClient.userDefaults.removeObject(forKey: mlsRebootstrapClaimIntentKey(cid: cid))
    }

    private func loadMlsRebootstrapCheckpoint(cid: String) -> E2eeMlsRebootstrapCheckpoint? {
        guard let data = mlsClient.userDefaults.data(
            forKey: mlsRebootstrapCheckpointKey(cid: cid)
        ) else { return nil }
        return try? JSONDecoder().decode(E2eeMlsRebootstrapCheckpoint.self, from: data)
    }

    private func saveMlsRebootstrapCheckpoint(
        _ checkpoint: E2eeMlsRebootstrapCheckpoint
    ) throws {
        let data = try JSONEncoder().encode(checkpoint)
        mlsClient.userDefaults.set(
            data,
            forKey: mlsRebootstrapCheckpointKey(cid: checkpoint.cid)
        )
    }

    private func removeMlsRebootstrapCheckpoint(cid: String) {
        mlsClient.userDefaults.removeObject(forKey: mlsRebootstrapCheckpointKey(cid: cid))
    }

    func markTerminalDeviceUnauthorized(cid: String, operationId: String?) {
        terminalDeviceUnauthorizedStore.mark(
            userId: mlsClient.userId,
            deviceId: mlsClient.currentDeviceId,
            cid: cid,
            operationId: operationId
        )
    }

    func isTerminalDeviceUnauthorized(cid: String) -> Bool {
        terminalDeviceUnauthorizedStore.isFenced(
            userId: mlsClient.userId,
            deviceId: mlsClient.currentDeviceId,
            cid: cid
        )
    }

    /// Explicitly clears the terminal device-unauthorized recovery fence after verified re-authorization.
    public func clearTerminalDeviceUnauthorized(cid: String? = nil) {
        terminalDeviceUnauthorizedStore.clear(
            userId: mlsClient.userId,
            deviceId: mlsClient.currentDeviceId,
            cid: cid
        )
    }

    private func hasVerifiedLiveSync(_ cid: String) -> Bool {
        syncLock.lock(); defer { syncLock.unlock() }
        return !unverifiedLiveSyncScopes.contains(cid)
    }

    private func bootstrapCompletionState(for cid: ChannelId) -> E2eeChannelReadiness {
        func blocked(_ reason: String, _ state: E2eeChannelReadiness = .needsRetry) -> E2eeChannelReadiness {
            let alias = SHA256.hash(data: Data(cid.rawValue.utf8)).map { String(format: "%02x", $0) }.joined()
            log.info("session_readiness_guard scope_sha256=\(alias) reason=\(reason)", subsystems: .mls)
            return state
        }
        guard observedScopeMembership(cid.rawValue) == true else { return blocked("membership") }
        if resyncCoordinator.isDegradedNeedsUserRetry(cid: cid.rawValue) {
            return blocked("resync_budget_exhausted", .degradedNeedsUserRetry)
        }
        guard hasVerifiedLiveSync(cid.rawValue) else { return blocked("live_sync", .infrastructureRetryable) }
        if isScopeBlocked(cid.rawValue) { return blocked("protocol") }
        if let store = try? mlsClient.membershipMutationStore(),
           store.hasIntent(cid: cid.rawValue) || (try? store.load(cid: cid.rawValue)) != nil { return blocked("membership_mutation") }
        guard mlsClient.isGroupLoaded(cid: cid.rawValue) else { return blocked("group_missing", .failed) }
        if mlsClient.hasNonOperationalGroup(cid: cid.rawValue) { return blocked("group_nonoperational") }
        // This remains a lifecycle/sync UI state. `encryptedMessage` independently evaluates
        // crypto safety, so a merged exact receipt may send while post-sync reconciles.
        if hasLocalJoinReceipt(for: cid.rawValue) { return blocked("join_receipt") }
        return .ready
    }

    private func prepareBootstrapBatchSync(_ cid: ChannelId) {
        setReadiness(.syncing, for: cid.rawValue)
        if bootstrapQueue.ownsForegroundInvitation(cid) {
            runBootstrapBatchSync([cid], sessionBatch: false, foregroundInvitation: true)
            return
        }
        bootstrapQueue.prepareForBatchSync(cid)
        runNextBootstrap()
    }

    private func afterBootstrapDurableTurns(_ cid: ChannelId, completion: @escaping () -> Void) {
        let owner = sessionProgress.owner
        afterBootstrapDurableTurns(cid, owner: owner, completion: completion)
    }

    private func afterBootstrapDurableTurns(
        _ cid: ChannelId,
        owner: UUID,
        completion: @escaping () -> Void
    ) {
        guard sessionProgress.owns(owner), let user = mlsClient.userId else { return }
        let effectiveCid = mlsGroupCid(for: cid)
        let drainKeys: Set<String> = ["\(user)|\(cid.rawValue)", "\(user)|\(effectiveCid.rawValue)"]

        // Wait event-driven for scheduled parallel durable drains to complete before acquiring
        // a mutation-executor barrier so we never acquire ScopeLease (and starve tryAcquire) in
        // a polling loop while drains are active.
        whenDurableDrainsSettle(drainKeys: drainKeys) { [weak self] in
            guard let self, self.sessionProgress.owns(owner) else { return }
            let barrierEffectiveCid = self.mlsGroupCid(for: cid)
            let operation = BlockOperation { [weak self] in
                guard let self, self.sessionProgress.owns(owner), let activeUser = self.mlsClient.userId else { return }
                let latestEffectiveCid = self.mlsGroupCid(for: cid)
                let checkKeys: Set<String> = [
                    "\(activeUser)|\(cid.rawValue)",
                    "\(activeUser)|\(latestEffectiveCid.rawValue)"
                ]
                self.durableApplyLock.lock()
                let pending = checkKeys.contains { self.scheduledDurableDrains.contains($0) }
                self.durableApplyLock.unlock()
                if pending {
                    self.afterBootstrapDurableTurns(cid, owner: owner, completion: completion)
                } else {
                    completion()
                }
            }
            self.readinessLock.lock()
            let isForeground = self.activeBootstrapCid == cid.rawValue
                || self.activeBootstrapCid == barrierEffectiveCid.rawValue
            self.readinessLock.unlock()
            operation.queuePriority = isForeground ? .high : .low
            self.enqueueGroupOperation(operation, cidStrings: [barrierEffectiveCid.rawValue])
        }
    }

    private func retainedRecoveryCandidates(in cids: [ChannelId]) -> [ChannelId] {
        guard !cids.isEmpty else { return [] }
        var serverEpochs: [String: Int] = [:]
        e2eReadContext.performAndWait {
            let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
            request.predicate = NSPredicate(format: "cid IN %@", cids.map(\.rawValue))
            for row in (try? e2eReadContext.fetch(request)) ?? [] {
                serverEpochs[row.cid] = row.mlsEpoch
            }
        }
        return cids.filter { cid in
            let raw = cid.rawValue
            if mlsClient.loadPendingGenerationJoin(cid: raw)?.externalJoinBody != nil {
                return observedScopeMembership(raw) == true && loadMlsRebootstrapCheckpoint(cid: raw) == nil
            }
            guard hasVerifiedLiveSync(raw),
                  observedScopeMembership(raw) == true,
                  !resyncCoordinator.isDegradedNeedsUserRetry(cid: raw),
                  !hasLocalJoinReceipt(for: raw),
                  loadMlsRebootstrapCheckpoint(cid: raw) == nil,
                  let group = try? mlsClient.loadGroup(with: raw) else {
                return false
            }
            if isScopeBlocked(raw) || mlsClient.hasNonOperationalGroup(cid: raw) {
                return true
            }
            let serverEpoch = serverEpochs[raw] ?? 0
            return serverEpoch > 0 && group.epoch() < UInt64(serverEpoch)
        }
    }

    private func shouldRecoverMissingAdmittedGroupAfterBatchSync(_ cid: ChannelId) -> Bool {
        let raw = cid.rawValue
        guard hasVerifiedLiveSync(raw),
              observedScopeMembership(raw) == true,
              !isScopeBlocked(raw),
              !mlsClient.isGroupLoaded(cid: raw),
              loadMlsRebootstrapCheckpoint(cid: raw) == nil else {
            return false
        }
        readinessLock.lock()
        let canAttempt = missingGroupRecoveryAttempted.insert(raw).inserted
        readinessLock.unlock()
        return canAttempt
    }

    private func runBootstrapBatchSync(_ cids: [ChannelId], full: Bool = false, sessionBatch: Bool = true,
                                       foregroundInvitation: Bool = false) {
        let owner = sessionProgress.owner
        if sessionBatch { sessionProgress.startReadiness(owner: owner) }
        let completed = { [weak self] in
            guard let self, self.sessionProgress.owns(owner) else { return }
            let repair = self.retainedRecoveryCandidates(in: cids)
            self.recoverRetainedGroups(repair) { [weak self] in
                guard let self, self.sessionProgress.owns(owner) else { return }
                var missingAdmitted: [ChannelId] = []
                for cid in cids {
                    if self.shouldRecoverMissingAdmittedGroupAfterBatchSync(cid) {
                        missingAdmitted.append(cid)
                        continue
                    }
                    let state = self.hasVerifiedLiveSync(cid.rawValue)
                        ? self.bootstrapCompletionState(for: cid) : .infrastructureRetryable
                    self.finishBootstrap(cid: cid, state: state, advanceQueue: foregroundInvitation)
                }
                if foregroundInvitation {
                    if let cid = missingAdmitted.first {
                        let trace = E2eeJoinTrace.Context(cid: cid.rawValue)
                        self.continueBootstrapAfterGenerationDiscovery(
                            cid: cid,
                            trace: trace,
                            invitationSyncCompleted: true
                        )
                    }
                    return
                }
                let missingRaw = Set(missingAdmitted.map(\.rawValue))
                self.bootstrapQueue.finishSyncBatch(cids, excludingDeferredSync: missingRaw)
                if !missingAdmitted.isEmpty {
                    _ = self.bootstrapQueue.requeueForMissingGroupRecovery(missingAdmitted)
                }
                self.runNextBootstrap()
            }
        }
        let batchRaw = Set(cids.map(\.rawValue))
        syncLock.lock()
        let hasPostExternalJoin = !recentlyExternalJoinedScopes.isDisjoint(with: batchRaw)
        recentlyExternalJoinedScopes.subtract(batchRaw)
        syncLock.unlock()
        let batchTrigger: SyncTelemetryTrigger = hasPostExternalJoin
            ? .postExternalJoin
            : (syncStartupTelemetry?.startupSyncTrigger() ?? .coldLogin)
        if full { performE2eSyncNow(trigger: "bootstrap_continuation", telemetryTrigger: batchTrigger, completion: completed) }
        else {
            let remaining = scopesNeedingBootstrapSync(cids)
            if remaining.isEmpty { completed() }
            else { performE2eChannelSync(cids: Set(remaining.map(\.rawValue)), telemetryTrigger: batchTrigger, completion: completed) }
        }
    }

    private func syncMembershipDates(_ cids: Set<String>) -> [String: Date] {
        let context = e2eReadContext
        return context.performAndWait {
            let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
            request.predicate = NSPredicate(format: "cid IN %@", Array(cids))
            request.relationshipKeyPathsForPrefetching = ["membership"]
            return Dictionary(uniqueKeysWithValues: ((try? context.fetch(request)) ?? []).compactMap { row in
                row.membership?.memberCreatedAt.map { (row.cid, $0.bridgeDate) }
            })
        }
    }

    private func scopesNeedingBootstrapSync(_ cids: [ChannelId]) -> [ChannelId] {
        let owner = sessionProgress.owner
        let memberships = syncMembershipDates(Set(cids.map(\.rawValue)))
        readinessLock.lock()
        let started = Dictionary(uniqueKeysWithValues: cids.compactMap { cid in
            bootstrapStartedAt[cid.rawValue].map { (cid.rawValue, $0) }
        })
        readinessLock.unlock()
        syncLock.lock()
        let coverage = Dictionary(uniqueKeysWithValues: cids.compactMap { cid -> (String, LiveSyncCoverage)? in
            guard let witness = liveSyncCoverage[cid.rawValue],
                  witness.demand == (scopeSyncDemand[cid.rawValue]?.id ?? owner),
                  !unverifiedLiveSyncScopes.contains(cid.rawValue) else { return nil }
            return (cid.rawValue, witness)
        })
        syncLock.unlock()
        return cids.filter { cid in
            guard let since = started[cid.rawValue], let witness = coverage[cid.rawValue],
                  witness.completedAt >= since, let requestedMembership = witness.membershipDate,
                  requestedMembership == memberships[cid.rawValue],
                  witness.marker == mlsClient.loadGenerationMarker(cid: cid.rawValue),
                  bootstrapCompletionState(for: cid) == .ready else { return true }
            return false
        }
    }

    private func finishBootstrap(cid: ChannelId, state: E2eeChannelReadiness, advanceQueue: Bool = true) {
        // Historical recovery belongs to an explicitly queried page, never a broad live-gap epoch scan.
        let trace = E2eeJoinTrace.Context(cid: cid.rawValue)
        setReadiness(state, for: cid.rawValue)
        let actual = trackedReadiness(for: cid.rawValue) ?? state
        readinessLock.lock()
        let started = bootstrapStartedAt.removeValue(forKey: cid.rawValue)
        missingGroupRecoveryAttempted.remove(cid.rawValue)
        readinessLock.unlock()
        let alias = SHA256.hash(data: Data(cid.rawValue.utf8)).map { String(format: "%02x", $0) }.joined()
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - (started ?? ProcessInfo.processInfo.systemUptime)) * 1000)
        let ready = [.ready, .recovered, .historyIncomplete].contains(actual)
        if ready { bootstrapQueue.completeInvitationSync(cid) }
        let result = ready ? "ready" : [.failed, .infrastructureRetryable].contains(actual) ? "failed" : "blocked"
        log.info("session_bootstrap scope_sha256=\(alias) stage=settled result=\(result) elapsed_ms=\(elapsed)", subsystems: .mls)
        if !ready {
            // A terminal queue turn can leave an intentional wait/rebootstrap state.
            // That is settled partial work, never an endlessly spinning success ticket.
            sessionProgress.record(scope: cid.rawValue,
                result: [.failed, .infrastructureRetryable].contains(actual) ? .failed : .blocked,
                owner: sessionProgress.owner)
        }
        let needsCatchUp = advanceQueue ? bootstrapQueue.finish(cid) : false
        trace.info(
            stage: "bootstrap_finished",
            source: "bootstrap",
            result: state.rawValue,
            receipt: joinReceiptTraceStatus(for: cid.rawValue),
            readiness: state.rawValue,
            groupLoaded: mlsClient.isGroupLoaded(cid: cid.rawValue),
            deferredSync: needsCatchUp
        )
        guard advanceQueue else { return }
        // An invite/WebSocket hint that arrived during pre-sync → join → post-sync must not
        // start a competing scope sync. Coalesce it into exactly one catch-up before starting
        // the next serialized external-join mutation.
        guard needsCatchUp else {
            runNextBootstrap()
            return
        }
        performE2eChannelSync(cids: Set([cid.rawValue]), telemetryTrigger: .postExternalJoin) { [weak self] in
            self?.runNextBootstrap()
        }
    }

    private func canPublishReady(scope: String, owner: UUID, minimumEpoch: UInt64? = nil) -> Bool {
        readinessLock.lock()
        let catchupTarget = bootstrapCatchupTargetEpochs[scope]
        readinessLock.unlock()
        let effectiveMinimumEpoch: UInt64? = {
            switch (minimumEpoch, catchupTarget) {
            case let (a?, b?): return max(a, b)
            case let (a?, nil): return a
            case let (nil, b?): return b
            case (nil, nil): return nil
            }
        }()
        return (try? performMlsMutation(cidString: scope) {
            guard self.sessionProgress.owns(owner), self.recoveryControlAllowsReady(cid: scope),
                  let cid = try? ChannelId(cid: scope),
                  self.bootstrapCompletionState(for: cid) == .ready,
                  let group = try? self.mlsClient.loadGroup(with: scope) else { return false }
            if let effectiveMinimumEpoch, !group.isOperational() || group.epoch() < effectiveMinimumEpoch { return false }
            return self.canEncrypt(in: group, scopeCid: scope)
        }) ?? false
    }

    func beginBootstrapCatchup(cid: ChannelId, targetEpoch: UInt64) {
        let scope = mlsGroupCid(for: cid).rawValue
        readinessLock.lock()
        bootstrapCatchupTargetEpochs[scope] = max(bootstrapCatchupTargetEpochs[scope] ?? 0, targetEpoch)
        readinessLock.unlock()
        setReadiness(.restoring, for: scope)
    }

    func finishBootstrapCatchup(cid: ChannelId, targetEpoch: UInt64) {
        let scope = mlsGroupCid(for: cid).rawValue
        let reachedTarget: Bool = (try? performMlsMutation(cidString: scope) {
            guard let group = try? self.mlsClient.loadGroup(with: scope) else { return false }
            return group.isOperational() && group.epoch() >= targetEpoch
        }) ?? false
        if reachedTarget {
            readinessLock.lock()
            if (bootstrapCatchupTargetEpochs[scope] ?? 0) <= targetEpoch {
                bootstrapCatchupTargetEpochs.removeValue(forKey: scope)
            }
            readinessLock.unlock()
            setReadiness(.ready, for: scope, allowUnreadyDowngrade: false)
        } else {
            setReadiness(.needsRetry, for: scope)
        }
    }

    func performE2eChannelSync(
        cid: ChannelId,
        telemetryTrigger: SyncTelemetryTrigger = .channelGap,
        completion: @escaping () -> Void
    ) {
        let scope = mlsGroupCid(for: cid)
        runSync(forCidStrings: [scope.rawValue], telemetryTrigger: telemetryTrigger, completion: completion)
    }

    private func setReadiness(
        _ requestedState: E2eeChannelReadiness,
        for cidString: String,
        allowUnreadyDowngrade: Bool = true
    ) {
        let owner = sessionProgress.owner
        let successStates: Set<E2eeChannelReadiness> = [.ready, .recovered, .historyIncomplete]
        var state = requestedState
        if successStates.contains(requestedState), !canPublishReady(scope: cidString, owner: owner) {
            guard allowUnreadyDowngrade else { return }
            state = .needsRetry
        }
        guard sessionProgress.owns(owner) else { return }
        let inProgressStates: Set<E2eeChannelReadiness> = [.restoring, .syncing, .joining, .rebootstrapping]
        if state != .manualInterventionRequired, isTerminalDeviceUnauthorized(cid: cidString) {
            state = .manualInterventionRequired
        } else if !successStates.contains(state),
                  !inProgressStates.contains(state),
                  state != .manualInterventionRequired,
                  state != .clientUpgradeRequired,
                  resyncCoordinator.isDegradedNeedsUserRetry(cid: cidString) {
            state = .degradedNeedsUserRetry
        }
        readinessLock.lock()
        let previousState = readinessByCid.updateValue(state, forKey: cidString)
        let terminalStates: Set<E2eeChannelReadiness> = [
            .ready,
            .recovered,
            .historyIncomplete,
            .clientUpgradeRequired,
            .infrastructureRetryable,
            .waitingForRepair,
            .manualInterventionRequired,
            .degradedNeedsUserRetry,
            .needsRetry,
            .failed,
        ]
        let callbacks = terminalStates.contains(state)
            ? readinessCallbacks.removeValue(forKey: cidString) ?? []
            : []
        if terminalStates.contains(state) {
            foregroundProofs.remove(cidString)
            prioritySyncRequestedCids.remove(cidString)
        }
        readinessLock.unlock()
        let progressResult: SessionSyncProgress.ScopeResult
        if successStates.contains(state) { progressResult = .ready }
        else if [.failed, .infrastructureRetryable].contains(state) { progressResult = .failed }
        else if terminalStates.contains(state) { progressResult = .blocked }
        else { progressResult = .pending }
        if successStates.contains(state) {
            checkpointBootstrap(cidString, owner: owner)
            syncStartupTelemetry?.markStartupMilestone(.firstChannelReady)
        }
        sessionProgress.record(scope: cidString, result: progressResult, owner: owner,
            invalidateReady: state == .joining || state == .rebootstrapping)
        E2eeJoinTrace.Context(cid: cidString).info(
            stage: "readiness_changed",
            source: "readiness",
            receipt: joinReceiptTraceStatus(for: cidString),
            readiness: state.rawValue,
            groupLoaded: mlsClient.isGroupLoaded(cid: cidString)
        )
        log.debug("[E2EReadiness] state=\(state.rawValue)", subsystems: .mls)
        if state != previousState {
            NotificationCenter.default.post(name: E2eeChannelReadiness.changed, object: sessionProgress)
        }
        callbacks.forEach { $0(state) }
    }

    private func trackedReadiness(for cidString: String) -> E2eeChannelReadiness? {
        readinessLock.lock()
        let state = readinessByCid[cidString]
        readinessLock.unlock()
        return state
    }

    private func isScopeBlocked(_ cidString: String) -> Bool {
        durableApplyLock.lock()
        let blocked = blockedDurableScopes.contains(cidString)
        durableApplyLock.unlock()
        return blocked
    }

    private func installedGenerationWelcomeBoundary(for cidString: String) throws -> E2eSyncEventEnvelope? {
        guard mlsClient.loadPendingGenerationJoin(cid: cidString) == nil,
              let marker = mlsClient.loadGenerationMarker(cid: cidString), marker.status == "active", marker.generation > 0,
              let groupId = marker.groupId, let account = mlsClient.userId, let device = mlsClient.currentDeviceId else { return nil }
        return try durableInboxStore.installedWelcomeBoundary(accountId: account, scopeCid: cidString,
            generation: marker.generation, groupId: groupId, deviceId: device,
            onContinuation: { [weak self] in
                self?.continueWelcomeBoundaryScan(cidString: cidString, account: account, device: device,
                    generation: marker.generation, groupId: groupId)
            })
    }

    private func continueWelcomeBoundaryScan(cidString: String, account: String, device: String,
                                             generation: UInt64, groupId: Data) {
        guard let provider = mlsClient.provider, let identity = mlsClient.identity,
              let key = try? E2eeDurableInboxStore.welcomeBoundaryScope(accountId: account, scopeCid: cidString,
                generation: generation, groupId: groupId, deviceId: device) else { return }
        let wakeKey = key + String(describing: ObjectIdentifier(provider)) + String(describing: ObjectIdentifier(identity))
        durableApplyLock.lock()
        let inserted = welcomeBoundaryWakes.insert(wakeKey).inserted
        durableApplyLock.unlock()
        guard inserted else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.durableApplyLock.lock(); self.welcomeBoundaryWakes.remove(wakeKey); self.durableApplyLock.unlock()
            guard self.mlsClient.userId == account, self.mlsClient.currentDeviceId == device,
                  self.mlsClient.provider === provider, self.mlsClient.identity === identity,
                  self.mlsClient.loadPendingGenerationJoin(cid: cidString) == nil,
                  let marker = self.mlsClient.loadGenerationMarker(cid: cidString), marker.status == "active",
                  marker.generation == generation, marker.groupId == groupId else { return }
            do {
                if try self.installedGenerationWelcomeBoundary(for: cidString) != nil,
                   self.mlsClient.userId == account, self.mlsClient.currentDeviceId == device,
                   self.mlsClient.provider === provider, self.mlsClient.identity === identity,
                   self.mlsClient.loadPendingGenerationJoin(cid: cidString) == nil,
                   let cid = try? ChannelId(cid: cidString) {
                    self.retryPendingGroupApplications(in: cid)
                    self.ensureE2eeReady(for: cid, completion: { _ in })
                }
            } catch {
                log.error("[E2EReadiness] state=needsRetry reason=welcome_boundary_proof_unavailable", subsystems: .mls)
            }
        }
    }

    private func hasLocalJoinReceipt(for cidString: String) -> Bool {
        if mlsClient.loadPendingGenerationJoin(cid: cidString)?.candidateFenceVersion == 1 { return true }
        guard let accountId = mlsClient.userId else { return false }
        do {
            if try installedGenerationWelcomeBoundary(for: cidString) != nil { return false }
            let finalized = try performMlsMutation(cidString: cidString) {
                guard self.mlsClient.userId == accountId,
                      self.mlsClient.loadPendingGenerationJoin(cid: cidString) == nil,
                      let receipt = try self.durableInboxStore.localJoinReceiptProof(accountId: accountId, scopeCid: cidString) else { return false }
                var witness: E2eeDurableInboxStore.InstalledJoinReceiptWitness?
                if receipt.status == .merged, receipt.requestDeviceId == self.mlsClient.currentDeviceId,
                   !self.mlsClient.hasNonOperationalGroup(cid: cidString),
                   let group = try? self.mlsClient.loadGroup(with: cidString), group.epoch() >= receipt.epoch,
                   let marker = self.mlsClient.loadGenerationMarker(cid: cidString), marker.status == "active" {
                    witness = .init(receipt: receipt, generation: marker.generation, groupId: marker.groupId)
                }
                return try self.durableInboxStore.finalizeAppliedLocalJoinReceiptIfPossible(
                    accountId: accountId, scopeCid: cidString, installedWitness: witness
                )
            }
            if finalized, let cid = try? ChannelId(cid: cidString) {
                normalizeHistoricalApplications(cid: cid)
                if let loadedGroup = try? mlsClient.loadGroup(with: cidString) {
                    mlsClient.captureVerifiedLkgBackup(
                        cid: cidString,
                        group: loadedGroup,
                        cursor: nil,
                        trigger: "external_join"
                    )
                    clearPendingLkgCoalescing(for: cidString)
                }
                retryPendingGroupApplications(in: cid)
                reDecryptPendingMessages(in: cid, trigger: "external_join_ready")
            }
            return try durableInboxStore.localJoinReceiptProof(
                accountId: accountId,
                scopeCid: cidString
            ) != nil
        } catch {
            // Fail closed: inability to verify durable join proof must never open the send gate.
            log.error(
                "[E2EReadiness] state=needsRetry reason=join_receipt_unavailable",
                subsystems: .mls
            )
            return true
        }
    }

    private func joinReceiptTraceStatus(for cidString: String) -> String {
        guard let accountId = mlsClient.userId else { return "no_account" }
        do {
            return try durableInboxStore.localJoinReceiptProof(
                accountId: accountId,
                scopeCid: cidString
            )?.status.rawValue ?? "none"
        } catch {
            return "unavailable"
        }
    }
    
    /// Deletes local MLS groups that are no longer in the active channel list.
    /// Compares all MLS-enabled channels stored in the database against the channel CIDs
    /// returned by the latest channel list API response. Any local MLS group whose CID is
    /// NOT in `activeChannelCids` is deleted along with its sync cursor.
    ///
    func cleanupOrphanedMlsGroups() {
        //        database.viewContext.performAndWait {
        //            let mlsJoinedChannels = ChannelDTO.fetchAllJoinedMlsEnabled(context: self.database.viewContext)
        //
        //            let mlsCIds = Set(mlsJoinedChannels.map { $0.cid })
        //            do {
        //                let mlsGroupIds = try mlsClient.getStoredGroupIdList()
        //                let orphanedGroupIds = Set(mlsGroupIds).subtracting(mlsCIds)
        //                for orphanedGroupId in orphanedGroupIds {
        //                    log.debug("[MLS] Deleting orphaned MLS group for \(orphanedGroupId)", subsystems: .mls)
        //                    try deleteGroup(cid: orphanedGroupId)
        //                    log.debug("[MLS] Deleted orphaned MLS group for \(orphanedGroupId)", subsystems: .mls)
        //                }
        //            } catch {
        //                log.error("[MLS] Cleanup orphaned MlsGroups failed: \(error)", subsystems: .mls)
        //            }
        //        }
    }
    
    /// Fetches missed E2EE events for a single channel since its last known cursor,
    /// applying protocol messages and decrypting application messages in order.
    ///
    /// Uses the same `e2eSyncCursor` / `mlsGroupJoinedAt` anchor as `performE2eSync`.
    /// Automatically paginates if `has_more` is `true` in the response.
    ///
    /// - Parameter cid: The channel to sync.
    func repairLiveScope(_ cid: ChannelId, completion: @escaping (E2eeChannelReadiness) -> Void) {
        let groupCid = mlsGroupCid(for: cid)
        runSync(forCidStrings: [groupCid.rawValue], telemetryTrigger: .manualRefresh) { [weak self] in
            self?.ensureE2eeReady(for: groupCid, completion: completion)
        }
    }

    func performE2eChannelSync(
        cid: ChannelId,
        protocolEvent: MLSProtocolMessagePayload? = nil,
        telemetryTrigger: SyncTelemetryTrigger = .channelGap
    ) {
        let scope = mlsGroupCid(for: cid)
        var protocolDigest: String?
        if let event = protocolEvent, let payload = event.processData {
            // Realtime is a wake-up hint, never acceptance or Ready authority.
            // Two deliveries of identical protocol bytes must not look like a
            // newer demand arriving during the first request.
            var hash = SHA256()
            let groupId = event.groupId ?? []
            hash.update(data: Data("\(scope.rawValue)|\(event.type.rawValue)|\(event.groupGeneration)|\(event.epoch)|\(groupId.count)|".utf8))
            hash.update(data: Data(groupId))
            hash.update(data: payload)
            protocolDigest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
        syncLock.lock()
        if protocolDigest == nil || scopeSyncDemand[scope.rawValue]?.protocolDigest != protocolDigest {
            // A->B->A must stay newer than the HTTP that captured the first A.
            scopeSyncDemand[scope.rawValue] = ScopeSyncDemand(id: UUID(), protocolDigest: protocolDigest)
        }
        syncLock.unlock()
        // Preparation already owns this scope. Wakeups before its batch starts are
        // covered by that batch; wakeups during transport retain one trailing turn.
        guard !bootstrapQueue.deferSyncIfAdmitted(scope) else {
            let syncKind = SyncStartupTelemetry.classifySyncKind(for: .e2eSync) ?? .globalSync
            syncStartupTelemetry?.recordCoalescedSyncCall(
                syncKind: syncKind,
                trigger: telemetryTrigger,
                scopeCount: 1,
                scopeKey: SyncStartupTelemetry.scopeKey(for: [scope.rawValue]),
                coalescedCount: 1,
                matchAnyInFlightOfSameKind: true
            )
            return
        }
        runSync(forCidStrings: [scope.rawValue], telemetryTrigger: telemetryTrigger, completion: nil)
    }

    /// Owner diagnostics: read at most 500 retained envelopes without changing cursor,
    /// membership or MLS state. Only protocol identity/hash is logged; never raw blobs.
    private func auditRetainedMembershipIfRequested() {
#if DEBUG
        guard let cid = ProcessInfo.processInfo.environment["ERMIS_MLS_AUDIT_CID"],
              let accountId = mlsClient.userId, (try? ChannelId(cid: cid)) != nil else { return }
        let context = database.backgroundReadOnlyContext
        context.perform {
            do {
                let request = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
                request.predicate = NSPredicate(format: "accountId == %@ AND scopeCid == %@", accountId, cid)
                request.sortDescriptors = [NSSortDescriptor(keyPath: \E2eeInboxEventDTO.createdAt, ascending: true)]
                request.fetchLimit = 500
                let records = try context.fetch(request)
                log.info("mls_membership_audit stage=retained rows=\(records.count) limit=500", subsystems: .mls)
                for record in records {
                    let envelope = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: record.rawEnvelope)
                    switch envelope.event {
                    case .protocol(let data):
                        let hash = data.commit.map { SHA256.hash(data: Data($0)).prefix(6).map { String(format: "%02x", $0) }.joined() } ?? "none"
                        log.info(
                            "mls_membership_trace stage=protocol event_id=\(envelope.eventId) epoch=\(data.epoch) "
                                + "sender_user=\(data.user.userId) sender_device=\(data.deviceId ?? "none") commit_hash=\(hash)",
                            subsystems: .mls
                        )
                    case .memberRemoved(let data, let time):
                        log.info(
                            "mls_membership_trace stage=removed event_id=\(envelope.eventId) created_at_ms=\(Int64(time.timeIntervalSince1970 * 1000)) "
                                + "self_remove=\(data.selfRemove) target_user=\(data.memberContainer.member?.userId ?? "none")",
                            subsystems: .mls
                        )
                    default: break
                    }
                }
            } catch {
                log.error("mls_membership_audit stage=read_failed", subsystems: .mls)
            }
        }
#endif
    }

    /// Synchronizes the canonical MLS scope after Bellboy rejected an exact application-message
    /// intent as stale. Completion runs only after the sync pagination and queued MLS/Core Data
    /// apply barrier finish. The caller may then generate one replacement ciphertext while
    /// retaining the same logical message ID and envelope metadata.
    func recoverMessageEpoch(
        in cid: ChannelId,
        minimumEpoch: Int64,
        completion: @escaping (Result<UInt64, Error>) -> Void
    ) {
        guard minimumEpoch >= 0 else {
            completion(.failure(E2eeMessageEpochRecoveryError.invalidRejection))
            return
        }
        let groupCid = mlsGroupCid(for: cid)
        if unifiedSyncSchedulerEnabled {
            let scheduler = unifiedSyncScheduler
            Task { await scheduler.promotePendingScope(cid: groupCid.rawValue, to: .p0Critical) }
        }
        runSync(forCidStrings: [groupCid.rawValue], telemetryTrigger: .sendBlocked) { [weak self] in
            guard let self else {
                completion(.failure(E2eeMessageEpochRecoveryError.ownerReleased))
                return
            }
            do {
                let group = try self.mlsClient.loadGroup(with: groupCid.rawValue)
                let localEpoch = UInt64(group.epoch())
                guard localEpoch >= UInt64(minimumEpoch) else {
                    completion(.failure(E2eeMessageEpochRecoveryError.scopeStillBehind(
                        local: localEpoch,
                        required: minimumEpoch
                    )))
                    return
                }
                guard self.canEncrypt(in: group, scopeCid: groupCid.rawValue) else {
                    completion(.failure(E2eeMessageEpochRecoveryError.scopeNotReady(
                        cid: groupCid.rawValue
                    )))
                    return
                }
                completion(.success(localEpoch))
            } catch {
                completion(.failure(error))
            }
        }
    }

    private func performE2eChannelSync(
        cids: Set<String>,
        telemetryTrigger: SyncTelemetryTrigger = .channelGap,
        completion: @escaping () -> Void
    ) {
        runSync(forCidStrings: cids, telemetryTrigger: telemetryTrigger, completion: completion)
    }

    /// Runs an E2EE sync for a specific set of channels. If a sync is already in flight the
    /// requested channels are queued (`pendingChannelSyncCids`) and drained in `finishSync`, so a
    /// freshly accepted/received channel is synced as soon as the current sync ends instead of
    /// being dropped. Cursor resolution runs on a background context to avoid blocking the UI.
    private func runSync(
        forCidStrings cidStrings: Set<String>,
        telemetryTrigger: SyncTelemetryTrigger = .channelGap,
        coalescedCount: Int = 0,
        completion: (() -> Void)?
    ) {
        guard !cidStrings.isEmpty else { return }
        let syncKind = SyncStartupTelemetry.classifySyncKind(for: .e2eSync) ?? .globalSync
        syncLock.lock()
        if isSyncing {
            pendingChannelSyncCids.formUnion(cidStrings)
            if pendingChannelSyncTrigger == nil {
                pendingChannelSyncTrigger = telemetryTrigger
            }
            pendingChannelSyncCoalescedCount += 1
            let overlapsActive = !activeSyncCids.isDisjoint(with: cidStrings)
            if let completion { pendingSyncCompletions.append(completion) }
            syncLock.unlock()
            syncStartupTelemetry?.recordCoalescedSyncCall(
                syncKind: syncKind,
                trigger: telemetryTrigger,
                scopeCount: cidStrings.count,
                scopeKey: SyncStartupTelemetry.scopeKey(for: cidStrings),
                coalescedCount: 1,
                duplicateOverride: overlapsActive
            )
            log.debug(
                "[E2eSync] mode=scoped state=coalesced scope_count=\(cidStrings.count)",
                subsystems: .mls
            )
            return
        }
        isSyncing = true
        activeSyncTrigger = telemetryTrigger
        activeSyncCoalescedCount = coalescedCount
        activeSyncEnqueuedAtMs = syncStartupTelemetry?.nowMs()
        syncProgressTicket = sessionProgress.begin("preparing")
        activeSyncCids = cidStrings
        unverifiedLiveSyncScopes.formUnion(cidStrings)
        successfulSyncScopes.removeAll()
        publishedCompletedSyncScopes.removeAll()
        deferredSyncCursors.removeAll()
        successfulSyncConnectionEpochs.removeAll()
        pendingSyncReadinessScopes.removeAll()
        if let completion { activeSyncCompletions = [completion] }
        syncLock.unlock()

        var cursors: [String: ScopeSyncCursorPayload] = [:]
        var membershipDates: [String: Date] = [:]
        let deviceLoginTime = loginTime
        let context = database.backgroundReadOnlyContext
        prepareLiveScopes(cidStrings) { [weak self] allowed in
        guard let self else { return }
        context.performAndWait {
            for cidString in allowed {
                guard let cid = try? ChannelId(cid: cidString),
                      let dto = ChannelDTO.load(cid: cid, context: context) else { continue }
                if let cursor = self.resolveSyncCursor(
                    cidString: cidString,
                    mlsJoinedAt: dto.mlsGroupJoinedAt,
                    memberCreatedAt: dto.membership?.memberCreatedAt,
                    deviceLoginTime: self.bootstrapQueue.needsInvitationSync(cid) ? nil : deviceLoginTime
                ) {
                    cursors[cidString] = cursor
                    membershipDates[cidString] = dto.membership?.memberCreatedAt?.bridgeDate
                }
            }
        }

        guard !cursors.isEmpty else {
            self.finishSync()
            log.debug(
                "[E2eSync] mode=scoped state=skipped reason=group_not_joined scope_count=\(cidStrings.count)",
                subsystems: .mls
            )
            return
        }
        log.debug("[E2eSync] Starting sync for \(cursors.count) channel(s)", subsystems: .mls)
        self.replayDurablePendingEvents(scopeCids: Set(cursors.keys))
        self.syncLock.lock(); self.activeSyncMembershipDates = membershipDates; self.syncLock.unlock()
        self.startSyncPages(cursors: cursors)
        }
    }

    /// Chunks multi-channel cursors into bounded `15-20` scope batches (with any active
    /// priority channel alone in chunk 0) and pipelines prefetching the next chunk (`max 2`
    /// chunks in-flight) while the current chunk persists/decrypts.
    private func startSyncPages(cursors: [String: ScopeSyncCursorPayload]) {
        sessionProgress.phase("syncing")
        guard !cursors.isEmpty else {
            finishSync()
            return
        }
        let owner = sessionProgress.owner
        let priorityCid = cursors.count > 1 ? activePrioritySyncCid(in: Set(cursors.keys)) : nil
        let chunks = Self.chunkScopeSyncCursors(cursors, priorityCid: priorityCid)
        guard let firstBatch = chunks.first else {
            finishSync()
            return
        }
        syncLock.lock()
        pendingInitialSyncCursorBatches = Array(chunks.dropFirst())
        deferredSyncCursors.removeAll()
        prefetchedSyncChunk?.waitingConsumer = nil
        prefetchedSyncChunk = nil
        syncLock.unlock()

        syncPage(cursors: firstBatch)
        if priorityCid == nil {
            maybePrefetchNextInitialBatch(owner: owner)
        }
    }

    private func maybePrefetchNextInitialBatch(owner: UUID) {
        guard sessionProgress.owns(owner) else { return }
        syncLock.lock()
        guard isSyncing,
              prefetchedSyncChunk == nil,
              deferredSyncCursors.isEmpty,
              !pendingInitialSyncCursorBatches.isEmpty else {
            syncLock.unlock()
            return
        }
        let queuedKeys = Set(pendingInitialSyncCursorBatches.flatMap(\.keys))
        if activePrioritySyncCid(in: queuedKeys) != nil {
            syncLock.unlock()
            return
        }
        let nextCursors = pendingInitialSyncCursorBatches.removeFirst()
        let requestedDemands = Dictionary(uniqueKeysWithValues: nextCursors.keys.map { ($0, scopeSyncDemand[$0]?.id ?? owner) })
        let requestedConnectionEpoch = connectionSyncEpoch
        let prefetchTrigger = activeSyncTrigger
        let (prefetchEndpoint, prefetchTelemetryCtx, prefetchSpan) = makeTelemetrySyncEndpoint(
            cursors: nextCursors,
            removedCursor: loadRemovedSyncCursor(),
            trigger: prefetchTrigger
        )
        let chunk = PrefetchedSyncChunk(
            owner: owner,
            cursors: nextCursors,
            requestedDemands: requestedDemands,
            requestedConnectionEpoch: requestedConnectionEpoch,
            telemetryContext: prefetchTelemetryCtx,
            scopeSyncSpan: prefetchSpan
        )
        prefetchedSyncChunk = chunk
        syncLock.unlock()

        for (cid, cursor) in nextCursors {
            log.info("mls_scope_trace stage=prefetched cid=\(cid) event_id=\(cursor.eventId) created_at=\(cursor.createdAt)", subsystems: .mls)
        }
        let deliverPrefetch: (Result<E2eSyncPayload, Error>) -> Void = { [weak self] result in
            guard let self, self.sessionProgress.owns(owner) else {
                prefetchTelemetryCtx?.handle.finish(result: .cancelled, returnedEvents: 0)
                prefetchSpan?.end()
                return
            }
            self.syncLock.lock()
            guard self.prefetchedSyncChunk === chunk else {
                self.syncLock.unlock()
                prefetchTelemetryCtx?.handle.finish(result: .cancelled, returnedEvents: 0)
                prefetchSpan?.end()
                return
            }
            chunk.result = result
            let consumer = chunk.waitingConsumer
            if consumer != nil {
                chunk.waitingConsumer = nil
                self.prefetchedSyncChunk = nil
            }
            self.syncLock.unlock()
            consumer?(result)
        }
        guard unifiedSyncSchedulerEnabled else {
            apiClient.request(endpoint: prefetchEndpoint, completion: deliverPrefetch)
            return
        }
        let prefetchKind = SyncStartupTelemetry.classifySyncKind(for: .e2eSync) ?? .globalSync
        let prefetchRequest = SyncJobRequest(
            syncKind: prefetchKind,
            trigger: prefetchTrigger,
            priority: .p3Low,
            scopes: nextCursors.keys.sorted(),
            cursorKey: Self.canonicalCursorKey(for: nextCursors),
            scopeCursors: nextCursors,
            batchable: false,
            isForeground: false
        )
        let scheduler = unifiedSyncScheduler
        Task { [weak self] in
            guard let self, self.sessionProgress.owns(owner) else {
                deliverPrefetch(.failure(UnifiedSyncSchedulerError.sessionCancelled(reason: "owner_changed", epoch: 0)))
                return
            }
            do {
                let outcome = try await scheduler.schedule(prefetchRequest) { ctx in
                    prefetchTelemetryCtx?.handle.setQueueWaitMs(Double(ctx.queueWaitMs))
                    if ctx.attempt > 0 { prefetchTelemetryCtx?.handle.setRetryCount(ctx.attempt) }
                    let payload: E2eSyncPayload = try await withCheckedThrowingContinuation { cont in
                        self.apiClient.request(endpoint: prefetchEndpoint) { res in
                            cont.resume(with: res)
                        }
                    }
                    return SyncExecutionResult(
                        returnedEvents: SyncStartupTelemetry.returnedEventsCount(from: payload),
                        httpStatus: prefetchTelemetryCtx?.observedHttpStatus ?? 200,
                        hasMore: false,
                        payload: AnySendableBox(payload)
                    )
                }
                if let payload = outcome.payload?.typed(as: E2eSyncPayload.self) {
                    deliverPrefetch(.success(payload))
                } else {
                    deliverPrefetch(.failure(ClientError.Unexpected("missing_prefetch_payload")))
                }
            } catch {
                deliverPrefetch(.failure(error))
            }
        }
    }

    /// Invalidates any speculatively prefetched chunk whenever `removed_channels` reports
    /// `hasMore` or non-empty `retiredBoundaries`, re-queuing its cursors (with retired
    /// boundaries advanced) at the front of `pendingInitialSyncCursorBatches` so removal
    /// ordering is strictly preserved.
    private func invalidatePrefetchedSyncChunkForRemovals(
        retiredBoundaries: [String: ScopeSyncCursorPayload]
    ) {
        func advance(_ map: [String: ScopeSyncCursorPayload]) -> [String: ScopeSyncCursorPayload] {
            guard !retiredBoundaries.isEmpty else { return map }
            var updated = map
            for (cid, boundary) in retiredBoundaries {
                if let existing = updated[cid], boundary.isStrictlyAfter(existing) {
                    updated[cid] = boundary
                }
            }
            return updated
        }

        syncLock.lock()
        var cancelledPrefetched: PrefetchedSyncChunk?
        if let prefetched = prefetchedSyncChunk {
            prefetchedSyncChunk = nil
            prefetched.waitingConsumer = nil
            cancelledPrefetched = prefetched
            pendingInitialSyncCursorBatches.insert(advance(prefetched.cursors), at: 0)
        }
        if !retiredBoundaries.isEmpty {
            pendingInitialSyncCursorBatches = pendingInitialSyncCursorBatches.map(advance)
            deferredSyncCursors = advance(deferredSyncCursors)
        }
        syncLock.unlock()
        if let cancelledPrefetched {
            cancelledPrefetched.telemetryContext?.handle.finish(result: .cancelled, returnedEvents: 0)
            cancelledPrefetched.scopeSyncSpan?.end()
        }
    }

    private func syncNextInitialBatchOrFinish() {
        let owner = sessionProgress.owner
        syncLock.lock()
        if !deferredSyncCursors.isEmpty {
            let priorityCid = deferredSyncCursors.count > 1
                ? activePrioritySyncCid(in: Set(deferredSyncCursors.keys))
                : nil
            let nextBatch: [String: ScopeSyncCursorPayload]
            if let priorityCid,
               let priorityCursor = deferredSyncCursors.removeValue(forKey: priorityCid) {
                nextBatch = [priorityCid: priorityCursor]
            } else {
                let deferredChunks = Self.chunkScopeSyncCursors(deferredSyncCursors, priorityCid: nil)
                deferredSyncCursors.removeAll()
                if let first = deferredChunks.first {
                    nextBatch = first
                    if deferredChunks.count > 1 {
                        pendingInitialSyncCursorBatches.insert(contentsOf: deferredChunks.dropFirst(), at: 0)
                    }
                } else {
                    nextBatch = [:]
                }
            }
            syncLock.unlock()
            if !nextBatch.isEmpty {
                syncPage(cursors: nextBatch)
                if priorityCid == nil {
                    maybePrefetchNextInitialBatch(owner: owner)
                }
                return
            }
            syncLock.lock()
        }

        if let prefetched = prefetchedSyncChunk {
            let prefetchedKeys = Set(prefetched.cursors.keys)
            if prefetched.cursors.count > 1,
               let priorityCid = activePrioritySyncCid(in: prefetchedKeys),
               prefetched.result == nil {
                prefetchedSyncChunk = nil
                prefetched.waitingConsumer = nil
                let priorityCursor = prefetched.cursors[priorityCid]
                for (cid, cursor) in prefetched.cursors where cid != priorityCid {
                    deferredSyncCursors[cid] = cursor
                }
                syncLock.unlock()
                prefetched.telemetryContext?.handle.finish(result: .cancelled, returnedEvents: 0)
                prefetched.scopeSyncSpan?.end()
                if let priorityCursor {
                    syncPage(cursors: [priorityCid: priorityCursor])
                    return
                }
                syncLock.lock()
            } else if let readyResult = prefetched.result {
                prefetchedSyncChunk = nil
                syncLock.unlock()
                maybePrefetchNextInitialBatch(owner: owner)
                handleSyncPageResult(
                    readyResult,
                    owner: prefetched.owner,
                    cursors: prefetched.cursors,
                    requestedDemands: prefetched.requestedDemands,
                    requestedConnectionEpoch: prefetched.requestedConnectionEpoch,
                    materializationRetries: [:],
                    scopesWaitingForRemovals: nil,
                    telemetryContext: prefetched.telemetryContext,
                    scopeSyncSpan: prefetched.scopeSyncSpan
                )
                return
            } else {
                prefetched.waitingConsumer = { [weak self] result in
                    guard let self, self.sessionProgress.owns(owner) else {
                        prefetched.telemetryContext?.handle.finish(result: .cancelled, returnedEvents: 0)
                        prefetched.scopeSyncSpan?.end()
                        return
                    }
                    self.maybePrefetchNextInitialBatch(owner: owner)
                    self.handleSyncPageResult(
                        result,
                        owner: prefetched.owner,
                        cursors: prefetched.cursors,
                        requestedDemands: prefetched.requestedDemands,
                        requestedConnectionEpoch: prefetched.requestedConnectionEpoch,
                        materializationRetries: [:],
                        scopesWaitingForRemovals: nil,
                        telemetryContext: prefetched.telemetryContext,
                        scopeSyncSpan: prefetched.scopeSyncSpan
                    )
                }
                syncLock.unlock()
                return
            }
        }

        let queuedKeys = Set(pendingInitialSyncCursorBatches.flatMap(\.keys))
        if let priorityCid = activePrioritySyncCid(in: queuedKeys) {
            var extractedCursor: ScopeSyncCursorPayload?
            for idx in pendingInitialSyncCursorBatches.indices {
                if let cursor = pendingInitialSyncCursorBatches[idx].removeValue(forKey: priorityCid) {
                    extractedCursor = cursor
                    if pendingInitialSyncCursorBatches[idx].isEmpty {
                        pendingInitialSyncCursorBatches.remove(at: idx)
                    }
                    break
                }
            }
            syncLock.unlock()
            if let extractedCursor {
                syncPage(cursors: [priorityCid: extractedCursor])
                return
            }
            syncLock.lock()
        }

        let next = pendingInitialSyncCursorBatches.isEmpty
            ? nil
            : pendingInitialSyncCursorBatches.removeFirst()
        syncLock.unlock()
        if let next {
            syncPage(cursors: next)
            maybePrefetchNextInitialBatch(owner: owner)
        } else {
            finishSync()
        }
    }

    private func syncPage(cursors: [String: ScopeSyncCursorPayload],
                          materializationRetries: [String: Int] = [:],
                          scopesWaitingForRemovals: [String: ScopeSyncCursorPayload]? = nil) {
        let owner = sessionProgress.owner
        syncLock.lock()
        let requestedDemands = Dictionary(uniqueKeysWithValues: cursors.keys.map { ($0, scopeSyncDemand[$0]?.id ?? owner) })
        let requestedConnectionEpoch = connectionSyncEpoch
        let pageTrigger = activeSyncTrigger
        let pageCoalescedCount = activeSyncCoalescedCount
        activeSyncCoalescedCount = 0
        let pageEnqueuedAtMs = activeSyncEnqueuedAtMs
        activeSyncEnqueuedAtMs = nil
        syncLock.unlock()
        for (cid, cursor) in cursors {
            log.info("mls_scope_trace stage=requested cid=\(cid) event_id=\(cursor.eventId) created_at=\(cursor.createdAt)", subsystems: .mls)
        }
        let (syncEndpoint, telemetryContext, scopeSyncSpan) = makeTelemetrySyncEndpoint(
            cursors: cursors,
            removedCursor: loadRemovedSyncCursor(),
            trigger: pageTrigger,
            coalescedCount: pageCoalescedCount,
            enqueuedAtMs: pageEnqueuedAtMs
        )
        let deliverResult: (Result<E2eSyncPayload, Error>) -> Void = { [weak self] result in
            guard let self, self.sessionProgress.owns(owner) else {
                telemetryContext?.handle.finish(result: .cancelled, returnedEvents: 0)
                scopeSyncSpan?.end()
                return
            }
            self.handleSyncPageResult(
                result,
                owner: owner,
                cursors: cursors,
                requestedDemands: requestedDemands,
                requestedConnectionEpoch: requestedConnectionEpoch,
                materializationRetries: materializationRetries,
                scopesWaitingForRemovals: scopesWaitingForRemovals,
                telemetryContext: telemetryContext,
                scopeSyncSpan: scopeSyncSpan
            )
        }
        guard unifiedSyncSchedulerEnabled else {
            apiClient.request(endpoint: syncEndpoint, completion: deliverResult)
            return
        }
        let syncKind = SyncStartupTelemetry.classifySyncKind(for: .e2eSync) ?? .globalSync
        let sortedScopes = cursors.keys.sorted()
        let isForeground = activePrioritySyncCid(in: Set(sortedScopes)) != nil
            || pageTrigger == .sendBlocked
            || pageTrigger == .channelOpen
        let priority = UnifiedSyncScheduler.priority(for: pageTrigger, isForeground: isForeground)
        let request = SyncJobRequest(
            syncKind: syncKind,
            trigger: pageTrigger,
            priority: priority,
            scopes: sortedScopes,
            cursorKey: Self.canonicalCursorKey(for: cursors),
            scopeCursors: cursors,
            batchable: false,
            isForeground: isForeground
        )
        let scheduler = unifiedSyncScheduler
        Task { [weak self] in
            guard let self, self.sessionProgress.owns(owner) else {
                deliverResult(.failure(UnifiedSyncSchedulerError.sessionCancelled(reason: "owner_changed", epoch: 0)))
                return
            }
            do {
                let outcome = try await scheduler.schedule(request) { ctx in
                    telemetryContext?.handle.setQueueWaitMs(Double(ctx.queueWaitMs))
                    if ctx.attempt > 0 { telemetryContext?.handle.setRetryCount(ctx.attempt) }
                    if ctx.coalescedCount > 0 { telemetryContext?.handle.addCoalescedCount(ctx.coalescedCount) }
                    let payload: E2eSyncPayload = try await withCheckedThrowingContinuation { cont in
                        self.apiClient.request(endpoint: syncEndpoint) { res in
                            cont.resume(with: res)
                        }
                    }
                    return SyncExecutionResult(
                        returnedEvents: SyncStartupTelemetry.returnedEventsCount(from: payload),
                        httpStatus: telemetryContext?.observedHttpStatus ?? 200,
                        hasMore: false,
                        payload: AnySendableBox(payload)
                    )
                }
                if let payload = outcome.payload?.typed(as: E2eSyncPayload.self) {
                    deliverResult(.success(payload))
                } else {
                    deliverResult(.failure(ClientError.Unexpected("missing_sync_payload")))
                }
            } catch {
                deliverResult(.failure(error))
            }
        }
    }

    private func handleSyncPageResult(
        _ result: Result<E2eSyncPayload, Error>,
        owner: UUID,
        cursors: [String: ScopeSyncCursorPayload],
        requestedDemands: [String: UUID],
        requestedConnectionEpoch: UInt64,
        materializationRetries: [String: Int],
        scopesWaitingForRemovals: [String: ScopeSyncCursorPayload]?,
        telemetryContext: SyncTelemetryRequestContext? = nil,
        scopeSyncSpan: StartupPhaseToken? = nil
    ) {
        guard sessionProgress.owns(owner) else {
            telemetryContext?.handle.finish(result: .cancelled, returnedEvents: 0)
            scopeSyncSpan?.end()
            return
        }
        switch result {
        case .failure(let error):
            telemetryContext?.handle.finish(
                result: SyncStartupTelemetry.isCancellationError(error) ? .cancelled : .error,
                returnedEvents: 0,
                httpStatus: telemetryContext?.observedHttpStatus ?? SyncStartupTelemetry.extractHttpStatusCode(from: error)
            )
            scopeSyncSpan?.end()
            log.error(
                "[E2eSync] state=request_failed \(PrivacySafeLogMetadata.errorFields(error))",
                subsystems: .mls
            )
            sessionProgress.markPartial()
            syncNextInitialBatchOrFinish()
        case .success(let payload):
            let returnedEvents = SyncStartupTelemetry.returnedEventsCount(from: payload)
            guard let accountId = mlsClient.userId else {
                telemetryContext?.handle.finish(
                    result: .cancelled,
                    returnedEvents: 0,
                    httpStatus: telemetryContext?.observedHttpStatus
                )
                scopeSyncSpan?.end()
                log.error("[E2eSync] Discarding response without an active account", subsystems: .mls)
                finishSync()
                return
            }
            // Finish user-scoped removals before scheduling the MLS timeline. If the removal
            // feed continues, drain it without re-reading scope pages or advancing their cursors.
            let removedStartedAt = syncStartupTelemetry?.nowMs()
            let hasRemovedWork = payload.removedChannels?.events.isEmpty == false
            handleRemovedChannelsDetailed(payload.removedChannels) { [weak self] result in
                guard let self, self.sessionProgress.owns(owner), self.mlsClient.userId == accountId else {
                    telemetryContext?.handle.finish(result: .cancelled, returnedEvents: 0)
                    scopeSyncSpan?.end()
                    return
                }
                if hasRemovedWork, let removedStartedAt, let now = self.syncStartupTelemetry?.nowMs() {
                    telemetryContext?.handle.addDbPersistMs(now - removedStartedAt)
                }
                switch result {
                case .failure(let error):
                    telemetryContext?.handle.finish(
                        result: .error,
                        returnedEvents: 0,
                        httpStatus: telemetryContext?.observedHttpStatus
                    )
                    scopeSyncSpan?.end()
                    self.syncLock.lock()
                    self.successfulSyncScopes.removeAll()
                    self.successfulSyncConnectionEpochs.removeAll()
                    self.pendingSyncReadinessScopes.removeAll()
                    let droppedPrefetch = self.prefetchedSyncChunk
                    self.prefetchedSyncChunk?.waitingConsumer = nil
                    self.prefetchedSyncChunk = nil
                    self.syncLock.unlock()
                    droppedPrefetch?.telemetryContext?.handle.finish(result: .cancelled, returnedEvents: 0)
                    droppedPrefetch?.scopeSyncSpan?.end()
                    log.error(
                        "[E2eSync] state=removed_cleanup_blocked " + PrivacySafeLogMetadata.errorFields(error),
                        subsystems: .mls
                    )
                    self.finishSync()
                case .success(let outcome):
                    if outcome.hasMore || !outcome.retiredBoundaries.isEmpty {
                        self.invalidatePrefetchedSyncChunkForRemovals(retiredBoundaries: outcome.retiredBoundaries)
                    }
                    func advanceRetiredCursors(_ map: [String: ScopeSyncCursorPayload]) -> [String: ScopeSyncCursorPayload] {
                        guard !outcome.retiredBoundaries.isEmpty else { return map }
                        var updated = map
                        for (cid, boundary) in outcome.retiredBoundaries {
                            if let existing = updated[cid], boundary.isStrictlyAfter(existing) {
                                updated[cid] = boundary
                            }
                        }
                        return updated
                    }
                    if outcome.hasMore {
                        telemetryContext?.handle.finish(
                            result: .success,
                            returnedEvents: returnedEvents,
                            httpStatus: telemetryContext?.observedHttpStatus
                        )
                        scopeSyncSpan?.end()
                        self.syncPage(cursors: [:], materializationRetries: materializationRetries,
                                      scopesWaitingForRemovals: advanceRetiredCursors(scopesWaitingForRemovals ?? cursors))
                    } else if let waiting = scopesWaitingForRemovals, !waiting.isEmpty {
                        telemetryContext?.handle.finish(
                            result: .success,
                            returnedEvents: returnedEvents,
                            httpStatus: telemetryContext?.observedHttpStatus
                        )
                        scopeSyncSpan?.end()
                        self.syncPage(cursors: advanceRetiredCursors(waiting), materializationRetries: materializationRetries)
                    } else {
                        var staleRetiredRefetchCursors: [String: ScopeSyncCursorPayload] = [:]
                        for (cid, boundary) in outcome.retiredBoundaries {
                            if let requested = cursors[cid], boundary.isStrictlyAfter(requested) {
                                staleRetiredRefetchCursors[cid] = boundary
                            }
                        }
                        self.applyScopeSyncPage(payload, accountId: accountId, owner: owner,
                            requestedDemands: requestedDemands, requestedConnectionEpoch: requestedConnectionEpoch,
                            cursors: cursors, materializationRetries: materializationRetries,
                            skipScopes: Set(staleRetiredRefetchCursors.keys),
                            refetchCursors: staleRetiredRefetchCursors,
                            telemetryContext: telemetryContext,
                            scopeSyncSpan: scopeSyncSpan,
                            returnedEvents: returnedEvents)
                    }
                }
            }
        }
    }

    private func applyScopeSyncPage(_ payload: E2eSyncPayload, accountId: String, owner: UUID,
                                    requestedDemands: [String: UUID], requestedConnectionEpoch: UInt64,
                                    cursors: [String: ScopeSyncCursorPayload],
                                    materializationRetries: [String: Int],
                                    skipScopes: Set<String> = [],
                                    refetchCursors: [String: ScopeSyncCursorPayload] = [:],
                                    telemetryContext: SyncTelemetryRequestContext? = nil,
                                    scopeSyncSpan: StartupPhaseToken? = nil,
                                    returnedEvents: Int = 0) {
        var nextCursors: [String: ScopeSyncCursorPayload] = [:]
        var failedScopes: Set<String> = []
        var retryCursors: [String: ScopeSyncCursorPayload] = [:]
        var nextRetries = materializationRetries
        var scheduledDrainKeysForTelemetry: Set<String> = []
        let pageRunForTelemetry: SyncPageTelemetryRun? = telemetryContext.map {
            SyncPageTelemetryRun(
                context: $0,
                scopeSyncSpan: scopeSyncSpan,
                returnedEvents: returnedEvents,
                outcome: .success,
                httpStatus: $0.observedHttpStatus
            )
        }

        self.readinessLock.lock()
        let active = self.activeBootstrapCid
        self.readinessLock.unlock()
        let deletedScopes = Set((payload.removedChannels?.events ?? [])
            .filter { $0.removalType == "channel_deleted" }.map(\.cid))
        let excludedScopes = deletedScopes.union(skipScopes)
        var remainingChannels: [(String, E2eSyncChannelPayload)] = payload.channels
            .filter { $0.key != active && !excludedScopes.contains($0.key) }
            .map { ($0.key, $0.value) }
        if let active, !excludedScopes.contains(active), let foreground = payload.channels[active] {
            remainingChannels.insert((active, foreground), at: 0)
        }
        var processedCids = Set<String>()
        var preemptedBackground = false
        while !remainingChannels.isEmpty {
            // Dynamically check before EVERY batch: if the user clicked a channel that is still
            // inside `remainingChannels`, process that priority channel alone first so page 2
            // preemption can immediately kick in. Otherwise persist all remaining channels in
            // this chunk in ONE batched Core Data transaction + ONE `saveSyncCursors` write.
            let remainingKeys = Set(remainingChannels.map(\.0))
            let entriesToProcess: [(String, E2eSyncChannelPayload)]
            if let priorityInResponse = activePrioritySyncCid(in: remainingKeys),
               let idx = remainingChannels.firstIndex(where: { $0.0 == priorityInResponse }) {
                entriesToProcess = [remainingChannels.remove(at: idx)]
            } else {
                // If no active priority channel remains in this response, check whether a clicked
                // channel already finished page 1 with `has_more` or is waiting outside this
                // response; if so, pause remaining background channels at their original cursors
                // so the priority channel gets the immediate next HTTP turn.
                syncLock.lock()
                let pendingNeedsSync = Set(pendingChannelSyncCids.filter {
                    !successfulSyncScopes.contains($0) || successfulSyncDemand[$0] != (scopeSyncDemand[$0]?.id ?? owner)
                })
                let outsideCandidates = Set(nextCursors.keys.filter { payload.channels[$0]?.hasMore == true && !failedScopes.contains($0) })
                    .union(deferredSyncCursors.keys)
                    .union(prefetchedSyncChunk.map { Set($0.cursors.keys) } ?? [])
                    .union(pendingInitialSyncCursorBatches.flatMap(\.keys))
                    .union(pendingNeedsSync)
                syncLock.unlock()
                if activePrioritySyncCid(in: outsideCandidates) != nil {
                    syncLock.lock()
                    for (skippedCid, _) in remainingChannels {
                        if let originalCursor = cursors[skippedCid] {
                            deferredSyncCursors[skippedCid] = originalCursor
                        }
                    }
                    syncLock.unlock()
                    preemptedBackground = true
                    break
                }
                entriesToProcess = remainingChannels
                remainingChannels.removeAll(keepingCapacity: true)
            }

            var validEntries: [(cidString: String, cid: ChannelId, payload: E2eSyncChannelPayload)] = []
            validEntries.reserveCapacity(entriesToProcess.count)
            var batchPages: [E2eeDurableInboxStore.BatchPageInput] = []
            batchPages.reserveCapacity(entriesToProcess.count)

            for (cidString, channelPayload) in entriesToProcess {
                processedCids.insert(cidString)
                guard let cid = try? ChannelId(cid: cidString) else {
                    self.sessionProgress.markPartial()
                    failedScopes.insert(cidString)
                    log.error("[E2eSync] state=invalid_scope_cid", subsystems: .mls)
                    continue
                }
                for event in channelPayload.events {
                    if case .protocol = event.event {
                        log.info("mls_scope_trace stage=protocol_received cid=\(cidString) event_id=\(event.eventId) created_at=\(event.createdAtRaw)", subsystems: .mls)
                    }
                }
                let allowFilteredNextCursor: Bool = {
                    guard channelPayload.events.isEmpty,
                          channelPayload.hasMore,
                          channelPayload.filteredCursorSafe,
                          let nextCursor = channelPayload.nextCursor else { return false }
                    if let original = cursors[cidString] {
                        return nextCursor.isStrictlyAfter(original)
                    }
                    return true
                }()
                validEntries.append((cidString: cidString, cid: cid, payload: channelPayload))
                batchPages.append(E2eeDurableInboxStore.BatchPageInput(
                    scopeCid: cidString,
                    events: channelPayload.events,
                    hasMore: channelPayload.hasMore,
                    nextCursor: channelPayload.nextCursor,
                    allowFilteredNextCursor: allowFilteredNextCursor
                ))
            }

            let persistStartedAt = self.syncStartupTelemetry?.nowMs()
            let persistResults = self.durableInboxStore.persistPagesBatch(
                accountId: accountId,
                pages: batchPages
            )
            if let persistStartedAt, let now = self.syncStartupTelemetry?.nowMs() {
                telemetryContext?.handle.addDbPersistMs(now - persistStartedAt)
            }

            var batchFetchCursors: [String: ScopeSyncCursorPayload] = [:]
            var succeededEntries: [(cidString: String, cid: ChannelId, payload: E2eSyncChannelPayload, persisted: E2eeDurableInboxStore.PersistPageResult)] = []
            succeededEntries.reserveCapacity(validEntries.count)
            let bootstrapOwner = self.bootstrapOwnerStamp()

            for item in validEntries {
                let cidString = item.cidString
                let channelPayload = item.payload
                guard let result = persistResults[cidString] else { continue }
                switch result {
                case .success(let persisted):
                    nextRetries.removeValue(forKey: cidString)
                    self.emitDurableInboxTelemetry(persisted.backlog)
                    if let fetchCursor = persisted.fetchCursor {
                        nextCursors[cidString] = fetchCursor
                        batchFetchCursors[cidString] = fetchCursor
                        if let bootstrapOwner {
                            try? self.mlsClient.removeRecoveryCheckpoint(key: self.initialJoinSyncKey(cidString, owner: bootstrapOwner))
                        }
                    }
                    succeededEntries.append((cidString: cidString, cid: item.cid, payload: channelPayload, persisted: persisted))
                case .failure(let error):
                    self.sessionProgress.markPartial()
                    failedScopes.insert(cidString)
                    let diagnosticId: String?
                    if case E2eeDurableInboxError.duplicateEventPayloadMismatch(let eventId) = error {
                        diagnosticId = eventId
                    } else {
                        diagnosticId = channelPayload.events.first?.eventId
                    }
                    if let diagnosticId {
                        MlsIncomingTrace.record(.scopePageFailed, uuid: diagnosticId, ciphertext: nil, error: error)
                    }
                    if case .invalidPagination = error as? E2eeDurableInboxError,
                       let original = cursors[cidString],
                       (materializationRetries[cidString] ?? 0) < 3 {
                        retryCursors[cidString] = original
                        nextRetries[cidString] = (materializationRetries[cidString] ?? 0) + 1
                        log.warning("[E2eSync] state=page_materialization_pending action=retry_same_cursor", subsystems: .mls)
                        continue
                    }
                    let repairCategory: String
                    switch error as? E2eeDurableInboxError {
                    case .backlogLimitExceeded(_, let scopePending, let accountPending):
                        repairCategory = "durable_backlog_limit"
                        log.error(
                            "[E2eTelemetry] durable_inbox_backlog_rejected scope_pending=\(scopePending) account_pending=\(accountPending)",
                            subsystems: .mls
                        )
                    case .pageTooLarge(_, let rawBytes, let maximumRawBytes):
                        repairCategory = "durable_page_too_large"
                        log.error(
                            "[E2eTelemetry] durable_inbox_page_rejected page_raw_bytes=\(rawBytes) maximum_raw_bytes=\(maximumRawBytes)",
                            subsystems: .mls
                        )
                    default:
                        repairCategory = "page_persistence_failed"
                    }
                    do {
                        try self.durableInboxStore.recordRepairIssue(
                            accountId: accountId,
                            scopeCid: cidString,
                            eventId: nil,
                            category: repairCategory,
                            details: String(describing: error)
                        )
                    } catch {
                        log.error(
                            "[E2eSync] state=page_repair_persist_failed "
                                + PrivacySafeLogMetadata.errorFields(error),
                            subsystems: .mls
                        )
                    }
                    log.error(
                        "[E2eSync] state=page_persist_failed \(PrivacySafeLogMetadata.errorFields(error))",
                        subsystems: .mls
                    )
                }
            }

            if !batchFetchCursors.isEmpty {
                // Rollback-only mirror for versions predating the durable store (single write per chunk).
                let cursorPersistStartedAt = self.syncStartupTelemetry?.nowMs()
                self.saveSyncCursors(batchFetchCursors)
                if let cursorPersistStartedAt, let now = self.syncStartupTelemetry?.nowMs() {
                    telemetryContext?.handle.addDbPersistMs(now - cursorPersistStartedAt)
                }
            }

            if let pageRunForTelemetry {
                let batchDrainKeys = Set(succeededEntries.compactMap { item -> String? in
                    item.persisted.insertedEvents.isEmpty ? nil : "\(accountId)|\(item.cidString)"
                })
                if !batchDrainKeys.isEmpty {
                    scheduledDrainKeysForTelemetry.formUnion(batchDrainKeys)
                    attachSyncPageRun(pageRunForTelemetry, toDrainKeys: batchDrainKeys)
                }
            }

            for item in succeededEntries {
                self.processE2eSyncEvents(
                    item.persisted.insertedEvents,
                    cid: item.cid,
                    cidString: item.cidString
                )
                if !item.payload.hasMore {
                    self.syncLock.lock()
                    if self.successfulSyncScopes.insert(item.cidString).inserted {
                        self.pendingSyncReadinessScopes.insert(item.cidString)
                    }
                    self.successfulSyncDemand[item.cidString] = requestedDemands[item.cidString]
                    self.successfulSyncConnectionEpochs[item.cidString] = max(
                        self.successfulSyncConnectionEpochs[item.cidString] ?? 0,
                        requestedConnectionEpoch
                    )
                    self.syncLock.unlock()
                }
            }
        }

        if let pageRunForTelemetry {
            pageRunForTelemetry.setOutcome(failedScopes.isEmpty ? .success : .error)
            awaitSyncPageRunDrain(pageRunForTelemetry, forDrainKeys: scheduledDrainKeysForTelemetry)
        } else {
            scopeSyncSpan?.end()
        }

        publishCompletedSyncScopes(owner: owner)
        var remaining = retryCursors
        for (cid, cursor) in refetchCursors where remaining[cid] == nil {
            remaining[cid] = cursor
        }
        for (cid, ch) in payload.channels where processedCids.contains(cid) && ch.hasMore && !failedScopes.contains(cid) {
            if let next = nextCursors[cid] { remaining[cid] = next }
        }
        // Check if an actively clicked priority scope needs an immediate dedicated HTTP turn
        // from `remaining`, `deferredSyncCursors`, or `pendingChannelSyncCids`.
        if retryCursors.isEmpty {
            syncLock.lock()
            let deferredKeys = Set(deferredSyncCursors.keys)
            let queuedBatchKeys = Set(pendingInitialSyncCursorBatches.flatMap(\.keys))
            let prefetchedKeys: Set<String> = prefetchedSyncChunk.map { Set($0.cursors.keys) } ?? []
            let pendingKeys = Set(pendingChannelSyncCids.filter {
                !successfulSyncScopes.contains($0) || successfulSyncDemand[$0] != (scopeSyncDemand[$0]?.id ?? owner)
            })
            syncLock.unlock()
            if remaining.count > 1,
               let priorityCid = activePrioritySyncCid(in: Set(remaining.keys)),
               let priorityCursor = remaining.removeValue(forKey: priorityCid) {
                syncLock.lock()
                for (cid, cursor) in remaining { deferredSyncCursors[cid] = cursor }
                syncLock.unlock()
                syncPage(cursors: [priorityCid: priorityCursor], materializationRetries: nextRetries)
                return
            }
            if activePrioritySyncCid(in: Set(remaining.keys)) == nil,
               let priorityDeferred = activePrioritySyncCid(in: deferredKeys) {
                syncLock.lock()
                for (cid, cursor) in remaining { deferredSyncCursors[cid] = cursor }
                let priorityCursor = deferredSyncCursors.removeValue(forKey: priorityDeferred)
                syncLock.unlock()
                if let priorityCursor {
                    syncPage(cursors: [priorityDeferred: priorityCursor], materializationRetries: nextRetries)
                    return
                }
            }
            if activePrioritySyncCid(in: Set(remaining.keys)) == nil,
               let priorityQueued = activePrioritySyncCid(in: queuedBatchKeys) {
                var priorityCursor: ScopeSyncCursorPayload?
                syncLock.lock()
                for (cid, cursor) in remaining { deferredSyncCursors[cid] = cursor }
                for idx in pendingInitialSyncCursorBatches.indices {
                    if let cursor = pendingInitialSyncCursorBatches[idx].removeValue(forKey: priorityQueued) {
                        priorityCursor = cursor
                        if pendingInitialSyncCursorBatches[idx].isEmpty {
                            pendingInitialSyncCursorBatches.remove(at: idx)
                        }
                        break
                    }
                }
                syncLock.unlock()
                if let priorityCursor {
                    syncPage(cursors: [priorityQueued: priorityCursor], materializationRetries: nextRetries)
                    return
                }
            }
            if activePrioritySyncCid(in: Set(remaining.keys)) == nil,
               let priorityPrefetched = activePrioritySyncCid(in: prefetchedKeys) {
                var priorityCursor: ScopeSyncCursorPayload?
                var readyPrefetch: (PrefetchedSyncChunk, Result<E2eSyncPayload, Error>)?
                var cancelledPrefetch: PrefetchedSyncChunk?
                syncLock.lock()
                if let prefetched = prefetchedSyncChunk,
                   let cursor = prefetched.cursors[priorityPrefetched] {
                    prefetchedSyncChunk = nil
                    prefetched.waitingConsumer = nil
                    for (cid, c) in remaining { deferredSyncCursors[cid] = c }
                    if let result = prefetched.result {
                        readyPrefetch = (prefetched, result)
                    } else {
                        cancelledPrefetch = prefetched
                        priorityCursor = cursor
                        for (cid, c) in prefetched.cursors where cid != priorityPrefetched {
                            deferredSyncCursors[cid] = c
                        }
                    }
                }
                syncLock.unlock()
                if let cancelledPrefetch {
                    cancelledPrefetch.telemetryContext?.handle.finish(result: .cancelled, returnedEvents: 0)
                    cancelledPrefetch.scopeSyncSpan?.end()
                }
                if let (prefetched, result) = readyPrefetch {
                    handleSyncPageResult(
                        result,
                        owner: prefetched.owner,
                        cursors: prefetched.cursors,
                        requestedDemands: prefetched.requestedDemands,
                        requestedConnectionEpoch: prefetched.requestedConnectionEpoch,
                        materializationRetries: [:],
                        scopesWaitingForRemovals: nil,
                        telemetryContext: prefetched.telemetryContext,
                        scopeSyncSpan: prefetched.scopeSyncSpan
                    )
                    return
                }
                if let priorityCursor {
                    syncPage(cursors: [priorityPrefetched: priorityCursor], materializationRetries: nextRetries)
                    return
                }
            }
            if activePrioritySyncCid(in: Set(remaining.keys)) == nil,
               let priorityPending = activePrioritySyncCid(in: pendingKeys) {
                var resolvedCursor: ScopeSyncCursorPayload?
                var resolvedMemberDate: Date?
                let context = database.backgroundReadOnlyContext
                let deviceLoginTime = loginTime
                context.performAndWait {
                    if let cid = try? ChannelId(cid: priorityPending),
                       let dto = ChannelDTO.load(cid: cid, context: context) {
                        resolvedCursor = self.resolveSyncCursor(
                            cidString: priorityPending,
                            mlsJoinedAt: dto.mlsGroupJoinedAt,
                            memberCreatedAt: dto.membership?.memberCreatedAt,
                            deviceLoginTime: self.bootstrapQueue.needsInvitationSync(cid) ? nil : deviceLoginTime
                        )
                        resolvedMemberDate = dto.membership?.memberCreatedAt?.bridgeDate
                    }
                }
                if let resolvedCursor {
                    syncLock.lock()
                    pendingChannelSyncCids.remove(priorityPending)
                    activeSyncCids.insert(priorityPending)
                    unverifiedLiveSyncScopes.insert(priorityPending)
                    if let resolvedMemberDate { activeSyncMembershipDates[priorityPending] = resolvedMemberDate }
                    for (cid, cursor) in remaining { deferredSyncCursors[cid] = cursor }
                    syncLock.unlock()
                    syncPage(cursors: [priorityPending: resolvedCursor], materializationRetries: nextRetries)
                    return
                }
            }
        }
        _ = preemptedBackground
        guard !remaining.isEmpty else {
            syncNextInitialBatchOrFinish()
            return
        }
        if retryCursors.isEmpty {
            syncPage(cursors: remaining, materializationRetries: nextRetries)
        } else {
            let retryPage = remaining
            let retryCounts = nextRetries
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
                guard let self, self.sessionProgress.owns(owner), self.mlsClient.userId == accountId else { return }
                self.syncLock.lock()
                let stillSyncing = self.isSyncing
                self.syncLock.unlock()
                guard stillSyncing else { return }
                self.syncPage(cursors: retryPage, materializationRetries: retryCounts)
            }
        }
    }

    /// Emits count-only E2EE backlog observations through the SDK logger. Host apps can route
    /// the existing logger destination into their telemetry backend. No event body, plaintext,
    /// ciphertext, key, user ID, or grant URL is included.
    private func emitDurableInboxTelemetry(_ snapshot: E2eeDurableInboxStore.BacklogSnapshot) {
        guard snapshot.warningThresholdExceeded else { return }
        log.warning(
            "[E2eTelemetry] durable_inbox_backlog_warning scope_pending=\(snapshot.scopePendingCount) account_pending=\(snapshot.accountPendingCount) inserted=\(snapshot.insertedEventCount) page_raw_bytes=\(snapshot.pageRawBytes)",
            subsystems: .mls
        )
    }
    
    /// Applies the user-scoped `removed_channels` cleanup stream from sync.
    ///
    /// For every channel the current user was removed from (self-leave, kicked, invite
    /// rejected) or that was deleted for everyone (`channel_deleted`), this deletes the
    /// local MLS group + its sync cursor, drops any messages buffered for that group, and
    /// removes the cached channel and its messages from the local DB. The removal cursor
    /// is advanced only AFTER cleanup, so an interrupted run re-delivers the events.
    ///
    /// Deleting the local group here is what lets a later re-add join cleanly via a fresh
    /// Welcome instead of replaying an old Welcome whose KeyPackage was already consumed.
    ///
    /// Completion succeeds with `true` when more removal pages remain. On any failure the cursor
    /// stays unchanged and sync stops, so the same page is replayed on the next attempt.
    private struct RemovedChannelsOutcome {
        let hasMore: Bool
        let retiredBoundaries: [String: ScopeSyncCursorPayload]
    }

    func handleRemovedChannels(
        _ removed: RemovedChannelsPayload?,
        completion: @escaping (Result<Bool, Error>) -> Void
    ) {
        handleRemovedChannelsDetailed(removed) { result in
            completion(result.map(\.hasMore))
        }
    }

    private func handleRemovedChannelsDetailed(
        _ removed: RemovedChannelsPayload?,
        completion: @escaping (Result<RemovedChannelsOutcome, Error>) -> Void
    ) {
        guard let removed else {
            completion(.success(.init(hasMore: false, retiredBoundaries: [:])))
            return
        }
        guard let accountId = mlsClient.userId else {
            completion(.failure(E2eeSyncApplyError.missingAccount))
            return
        }
        guard let nextCursor = removed.nextCursor else {
            if removed.events.isEmpty && !removed.hasMore {
                completion(.success(.init(hasMore: false, retiredBoundaries: [:])))
            } else {
                completion(.failure(E2eeDurableInboxError.invalidRemovedPagination))
            }
            return
        }

        let owner = sessionProgress.owner
        let scopeCids = Set(removed.events.map(\.cid))
        let operation = BlockOperation { [weak self] in
            guard let self, self.sessionProgress.owns(owner), self.mlsClient.userId == accountId else {
                completion(.failure(MlsMutationExecutorError.operationCancelled))
                return
            }
            do {
                var channelCids: Set<ChannelId> = []
                var cleanedScopeCids: Set<String> = []
                var removalBoundaries: [String: ScopeSyncCursorPayload] = [:]
                var retiredGroups: [ChannelId: Date] = [:]
                var retiredBoundaries: [String: ScopeSyncCursorPayload] = [:]

                for event in removed.events {
                    let cidString = event.cid
                    guard let cid = try? ChannelId(cid: cidString) else {
                        throw E2eeSyncApplyError.unsupportedEvent(type: "invalid removed cid: \(cidString)")
                    }

                    guard let removedAt = event.removedAt, let removalDate = Self.parseRemovedAt(removedAt) else {
                        throw E2eeDurableInboxError.invalidRemovedPagination
                    }
                    let disposition = self.removedChannelDisposition(cid: cid, removedAt: removalDate,
                                                                    removalType: event.removalType)
                    if disposition == .keep {
                        log.info("mls_scope_trace stage=removed_ignored cid=\(cidString) event_id=\(event.eventId ?? Self.zeroEventId) created_at=\(event.removedAt ?? "invalid")", subsystems: .mls)
                        log.debug(
                            "[E2eSync] state=removal_skipped reason=rejoined removal_type=\(event.removalType ?? "unknown")",
                            subsystems: .mls
                        )
                        continue
                    }

                    if disposition == .retireOldGroup {
                        // An interrupted successor Welcome can have a staged record while no group
                        // is loaded. Preserve that recovery state and the new membership.
                        if self.mlsClient.isGroupLoaded(cid: cidString) || self.mlsClient.hasRetiredLegacyBinding(cid: cidString) {
                            try self.mlsClient.deleteGroup(cid: cidString)
                        }
                        if let existingDate = retiredGroups[cid] {
                            retiredGroups[cid] = max(existingDate, removalDate)
                        } else {
                            retiredGroups[cid] = removalDate
                        }
                        let boundary = ScopeSyncCursorPayload(createdAt: removedAt, eventId: Self.zeroEventId)
                        if let existingBoundary = retiredBoundaries[cidString] {
                            if boundary.isStrictlyAfter(existingBoundary) {
                                retiredBoundaries[cidString] = boundary
                            }
                        } else {
                            retiredBoundaries[cidString] = boundary
                        }
                        log.debug("[E2eSync] state=old_mls_group_retired reason=newer_membership", subsystems: .mls)
                        continue
                    }

                    log.debug(
                        "[E2eSync] state=removed_cleanup_started removal_type=\(event.removalType ?? "unknown")",
                        subsystems: .mls
                    )
                    if self.mlsClient.isGroupLoaded(cid: cidString) || self.mlsClient.hasRetiredLegacyBinding(cid: cidString) {
                        try self.performMlsMutation(cidString: cidString) {
                            try self.mlsClient.deleteGroup(cid: cidString)
                        }
                    }
                    channelCids.insert(cid)
                    cleanedScopeCids.insert(cidString)
                    // This stream is ordered. Keep the last removal for this scope, never the
                    // global removal-page tail (which can belong to a different channel).
                    // Zero UUID conservatively replays the removal timestamp bucket.
                    removalBoundaries[cidString] = .init(createdAt: removedAt, eventId: Self.zeroEventId)
                    log.info("mls_scope_trace stage=removed_cleanup cid=\(cidString) event_id=\(event.eventId ?? Self.zeroEventId) created_at=\(removedAt)", subsystems: .mls)
                }

                // Core Data cleanup and removed-cursor advancement are atomic. If this throws,
                // already-deleted MLS groups remain safe because deletion is idempotent and the
                // unchanged server cursor will replay this page.
                try self.durableInboxStore.commitRemovedPage(
                    accountId: accountId,
                    channelCids: channelCids,
                    scopeCids: cleanedScopeCids,
                    removalBoundaries: removalBoundaries,
                    nextCursor: nextCursor,
                    retiredGroups: retiredGroups,
                    retiredBoundaries: retiredBoundaries
                )

                let retiredScopeStrings = Set(retiredGroups.keys.map(\.rawValue))
                if !cleanedScopeCids.isEmpty {
                    self.clearRealtimeState(forCids: cleanedScopeCids, scope: nil)
                }
                if !retiredScopeStrings.isEmpty {
                    self.clearRealtimeState(forCids: retiredScopeStrings, scope: nil)
                }
                self.durableApplyLock.lock()
                self.blockedDurableScopes.subtract(cleanedScopeCids)
                self.blockedDurableScopes.subtract(retiredScopeStrings)
                for scopeCid in cleanedScopeCids {
                    self.awaitingWelcomeSyncScopes.remove("\(accountId)|\(scopeCid)")
                }
                for scopeCid in retiredScopeStrings {
                    self.awaitingWelcomeSyncScopes.remove("\(accountId)|\(scopeCid)")
                }
                self.durableApplyLock.unlock()
                for scopeCid in cleanedScopeCids {
                    self.setRetainedReplayBlock(scopeCid, blocked: false)
                }
                for scopeCid in retiredScopeStrings {
                    self.setRetainedReplayBlock(scopeCid, blocked: false)
                }

                // Rollback-only mirrors for app versions predating the durable checkpoint.
                var cursorMirrors = removalBoundaries
                for (cid, boundary) in retiredBoundaries where cursorMirrors[cid] == nil {
                    if let existing = self.e2eSyncCursor(for: cid) {
                        if boundary.isStrictlyAfter(existing) {
                            cursorMirrors[cid] = boundary
                        }
                    } else {
                        cursorMirrors[cid] = boundary
                    }
                }
                self.saveSyncCursors(cursorMirrors)
                self.saveRemovedSyncCursor(nextCursor)
                completion(.success(.init(hasMore: removed.hasMore, retiredBoundaries: retiredBoundaries)))
            } catch {
                do {
                    try self.durableInboxStore.recordRepairIssue(
                        accountId: accountId,
                        scopeCid: E2eeSyncCheckpointDTO.removedScope,
                        eventId: removed.events.first?.eventId,
                        category: "removed_cleanup_failed",
                        details: String(describing: error)
                    )
                } catch {
                    log.error(
                        "[E2eSync] state=removed_cleanup_repair_persist_failed "
                            + PrivacySafeLogMetadata.errorFields(error),
                        subsystems: .mls
                    )
                }
                completion(.failure(error))
            }
        }
        operation.queuePriority = Operation.QueuePriority.low
        enqueueGroupOperation(operation, cidStrings: scopeCids)
    }

    /// Marks the current sync operation as finished so a new one can start, then drains any
    /// per-channel syncs that were requested while this one was running.
    private func finishSync() {
        syncLock.lock()
        let cids = activeSyncCids
        syncLock.unlock()

        guard !cids.isEmpty else {
            finishSessionDelta()
            return
        }

        finishSyncAfterDurableTurns(cids, owner: sessionProgress.owner)
    }

    private func resolveEffectiveScopeCids(for cids: Set<String>) -> [String: String] {
        var resolved: [String: String] = [:]
        resolved.reserveCapacity(cids.count)
        for raw in cids {
            let effectiveRaw = (try? ChannelId(cid: raw)).map { mlsGroupCid(for: $0).rawValue } ?? raw
            resolved[raw] = effectiveRaw
        }
        return resolved
    }

    private func finishSyncAfterDurableTurns(_ cids: Set<String>, owner: UUID) {
        guard sessionProgress.owns(owner), let accountId = mlsClient.userId else { return }
        let effectiveByRaw = resolveEffectiveScopeCids(for: cids)
        var drainKeys = Set<String>()
        drainKeys.reserveCapacity(cids.count * 2)
        var effectiveScopeCids = Set<String>()
        effectiveScopeCids.reserveCapacity(cids.count)
        for (raw, effectiveRaw) in effectiveByRaw {
            drainKeys.insert("\(accountId)|\(raw)")
            drainKeys.insert("\(accountId)|\(effectiveRaw)")
            effectiveScopeCids.insert(effectiveRaw)
        }

        // Wait event-driven for scheduled parallel durable drains to finish before acquiring
        // a single mutation-executor barrier so we never spin on ScopeLease acquisition.
        whenDurableDrainsSettle(drainKeys: drainKeys) { [weak self] in
            guard let self, self.sessionProgress.owns(owner) else { return }
            let barrier = BlockOperation { [weak self] in
                guard let self, self.sessionProgress.owns(owner), let activeAccountId = self.mlsClient.userId else { return }
                let latestEffectiveByRaw = self.resolveEffectiveScopeCids(for: cids)
                self.durableApplyLock.lock()
                let pending = cids.filter { raw in
                    if self.scheduledDurableDrains.contains("\(activeAccountId)|\(raw)") {
                        return true
                    }
                    if let effectiveRaw = latestEffectiveByRaw[raw],
                       self.scheduledDurableDrains.contains("\(activeAccountId)|\(effectiveRaw)") {
                        return true
                    }
                    return false
                }
                self.durableApplyLock.unlock()
                if pending.isEmpty {
                    self.finishSessionDelta()
                } else {
                    self.finishSyncAfterDurableTurns(pending, owner: owner)
                }
            }
            barrier.queuePriority = .low
            self.enqueueGroupOperation(barrier, cidStrings: effectiveScopeCids.isEmpty ? cids : effectiveScopeCids)
        }
    }

    /// The last successful page and this scope's durable drain establish its
    /// live-sync proof independently of other scopes. Queue admission remains
    /// owned by the original batch until its normal completion.
    private func publishCompletedSyncScopes(owner: UUID) {
        syncLock.lock()
        let cids = pendingSyncReadinessScopes
        pendingSyncReadinessScopes.removeAll()
        let work = syncProgressTicket?.work
        syncLock.unlock()
        guard let work else { return }
        readinessLock.lock()
        let foreground = activeBootstrapCid
        readinessLock.unlock()
        var ordered = cids.filter { $0 != foreground }.map { $0 }
        if let foreground, cids.contains(foreground) { ordered.insert(foreground, at: 0) }
        for raw in ordered {
            readinessLock.lock(); let dormant = dormantBootstrapScopes.contains(raw); readinessLock.unlock()
            if dormant { continue }
            guard let cid = try? ChannelId(cid: raw) else { continue }
            afterBootstrapDurableTurns(cid) { [weak self] in
                guard let self, self.sessionProgress.owns(owner) else { return }
                // The existing serialized provider turn also orders this check
                // before batch completion/replacement; old tickets cannot publish.
                self.syncLock.lock()
                let current = self.isSyncing && self.syncProgressTicket?.work == work
                    && self.successfulSyncScopes.contains(raw)
                var shouldDrainRealtime = false
                if current {
                    self.unverifiedLiveSyncScopes.remove(raw)
                    self.publishedCompletedSyncScopes.insert(raw)
                    if let syncedEpoch = self.successfulSyncConnectionEpochs[raw], syncedEpoch > 0 {
                        self.postConnectSyncedEpochByScope[raw] = max(
                            self.postConnectSyncedEpochByScope[raw] ?? 0,
                            syncedEpoch
                        )
                    }
                    self.realtimeGapScopes.remove(raw)
                    self.realtimeGapRetryAttempts.removeValue(forKey: raw)
                    shouldDrainRealtime = self.deferredRealtimeScopes.contains(raw)
                }
                self.syncLock.unlock()
                if current {
                    self.realtimeGapGate.unlockScope(raw)
                }
                guard current else { return }
                let inPreAdmissionInvitationSync = self.bootstrapQueue.isActiveBootstrap(cid)
                    && self.bootstrapQueue.needsInvitationSync(cid)
                if !inPreAdmissionInvitationSync, self.bootstrapCompletionState(for: cid) == .ready {
                    self.setReadiness(.ready, for: raw, allowUnreadyDowngrade: false)
                }
                if shouldDrainRealtime {
                    self.drainDeferredRealtimeScopeIfReady(raw)
                }
            }
        }
    }

    private func finishSessionDelta() {
        syncLock.lock()
        let include = syncIncludesStandard
        if include && standardSyncFinishing { syncLock.unlock(); return }
        if include { standardSyncFinishing = true }
        syncLock.unlock()
        completeSyncRun()
    }

    private func completeSyncRun() {
        let owner = sessionProgress.owner
        syncLock.lock()
        let completedCids = activeSyncCids
        let delivered = successfulSyncScopes, deliveredDemands = successfulSyncDemand
        let deliveredConnectionEpochs = successfulSyncConnectionEpochs
        let memberships = activeSyncMembershipDates
        activeSyncMembershipDates.removeAll()
        successfulSyncDemand.removeAll()
        successfulSyncConnectionEpochs.removeAll()
        unverifiedLiveSyncScopes.subtract(successfulSyncScopes)
        successfulSyncScopes.removeAll()
        publishedCompletedSyncScopes.removeAll()
        deferredSyncCursors.removeAll()
        pendingSyncReadinessScopes.removeAll()
        let progressTicket = syncProgressTicket
        syncProgressTicket = nil
        isSyncing = false
        let runPendingFullSync = pendingFullSyncAfterCurrent
        pendingFullSyncAfterCurrent = false
        let queuedFullTrigger = pendingFullSyncTrigger
        pendingFullSyncTrigger = nil
        let queuedFullCoalesced = pendingFullSyncCoalescedCount
        pendingFullSyncCoalescedCount = 0
        let queuedChannelTrigger = pendingChannelSyncTrigger
        pendingChannelSyncTrigger = nil
        let queuedChannelCoalesced = pendingChannelSyncCoalescedCount
        pendingChannelSyncCoalescedCount = 0
        syncIncludesStandard = false
        standardSyncFinishing = false
        activeSyncCids.removeAll()
        let completions = activeSyncCompletions
        activeSyncCompletions.removeAll()
        pendingInitialSyncCursorBatches.removeAll()
        let droppedPrefetch = prefetchedSyncChunk
        prefetchedSyncChunk?.waitingConsumer = nil
        prefetchedSyncChunk = nil
        // Same-demand duplicate notifications are already represented by this
        // successful durable delivery. New demand or failed transport keeps the
        // normal trailing run; this does not publish messaging readiness.
        let pending = pendingSyncCompletions.isEmpty ? Set(pendingChannelSyncCids.filter {
            !delivered.contains($0) || deliveredDemands[$0] != scopeSyncDemand[$0]?.id
        }) : pendingChannelSyncCids
        pendingChannelSyncCids.removeAll()
        let pendingCompletions = pendingSyncCompletions
        pendingSyncCompletions.removeAll()
        for scopeCid in delivered {
            if let syncedEpoch = deliveredConnectionEpochs[scopeCid], syncedEpoch > 0 {
                postConnectSyncedEpochByScope[scopeCid] = max(
                    postConnectSyncedEpochByScope[scopeCid] ?? 0,
                    syncedEpoch
                )
            }
            realtimeGapScopes.remove(scopeCid)
            realtimeGapRetryAttempts.removeValue(forKey: scopeCid)
            // #12-audit: Clear `needs_catchup` and rewind override ONLY after durable sync succeeds.
            needsCatchupScopes.remove(scopeCid)
            postJoinRewindCursors.removeValue(forKey: scopeCid)
        }
        if !runPendingFullSync && !fullSyncQueuedOnThrottle {
            for scopeCid in completedCids where deferredRealtimeScopes.contains(scopeCid)
                && !delivered.contains(scopeCid)
                && !pending.contains(scopeCid)
                && connectionSyncEpoch > 0
                && (postConnectSyncedEpochByScope[scopeCid] ?? 0) < connectionSyncEpoch {
                realtimeGapScopes.insert(scopeCid)
            }
        }
        let candidateDeferredScopes = deferredRealtimeScopes.filter { scopeCid in
            guard !pending.contains(scopeCid), !realtimeGapScopes.contains(scopeCid), !runPendingFullSync else { return false }
            if connectionSyncEpoch > 0 && (postConnectSyncedEpochByScope[scopeCid] ?? 0) < connectionSyncEpoch {
                return false
            }
            return delivered.contains(scopeCid) || !completedCids.contains(scopeCid)
        }
        var gapRetriesToSchedule: [(String, TimeInterval)] = []
        for scopeCid in completedCids where realtimeGapScopes.contains(scopeCid) && !pending.contains(scopeCid) {
            let attempts = realtimeGapRetryAttempts[scopeCid] ?? 0
            if attempts < 3 {
                realtimeGapRetryAttempts[scopeCid] = attempts + 1
                let delay = TimeInterval(2 << attempts)
                gapRetriesToSchedule.append((scopeCid, delay))
            }
        }
        syncLock.unlock()
        if let droppedPrefetch {
            droppedPrefetch.telemetryContext?.handle.finish(result: .cancelled, returnedEvents: 0)
            droppedPrefetch.scopeSyncSpan?.end()
        }
        for scopeCid in delivered {
            realtimeGapGate.unlockScope(scopeCid)
        }

        let now = ProcessInfo.processInfo.systemUptime
        let coverage = delivered.compactMap { cid -> (String, LiveSyncCoverage)? in
            guard let demand = deliveredDemands[cid] else { return nil }
            return (cid, LiveSyncCoverage(completedAt: now, demand: demand,
                marker: mlsClient.loadGenerationMarker(cid: cid), membershipDate: memberships[cid]))
        }
        syncLock.lock()
        if sessionProgress.owns(owner), !isSyncing {
            for (cid, witness) in coverage { liveSyncCoverage[cid] = witness }
        }
        syncLock.unlock()

        if let progressTicket { sessionProgress.end(progressTicket, retry: { [weak self] in self?.performE2eSync(trigger: "progress_retry") }) }
        completions.forEach { $0() }
        for cidString in completedCids {
            if let cid = try? ChannelId(cid: cidString) { recoverSkippedCaptionUpdates(in: cid) }
            // A prior binary may have retained same-epoch applications behind
            // the old generation's merged join receipt. Re-evaluate those rows
            // only after this real scope invocation proves an installed Welcome.
            if let cid = try? ChannelId(cid: cidString),
               (try? installedGenerationWelcomeBoundary(for: cidString)) != nil {
                retryPendingGroupApplications(in: cid)
            }
            let canRebaseReady = (try? mlsClient.membershipMutationStore().load(cid: cidString))?.canRebase == true
            membershipRequestLock.lock()
            let due = canRebaseReady || Date().timeIntervalSince(membershipLastAttempt[cidString] ?? .distantPast) >= 30
            membershipRequestLock.unlock()
            if due, let cid = try? ChannelId(cid: cidString) {
                _ = try? resumeMembershipMutation(cid: cid, completion: { _ in })
            }
        }

        for scopeCid in candidateDeferredScopes {
            drainDeferredRealtimeScopeIfReady(scopeCid)
        }
        for (scopeCid, delay) in gapRetriesToSchedule {
            guard let cid = try? ChannelId(cid: scopeCid) else { continue }
            syncThrottleQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.syncLock.lock()
                let stillGapped = self.realtimeGapScopes.contains(scopeCid)
                self.syncLock.unlock()
                guard stillGapped else { return }
                self.performE2eChannelSync(cid: cid, telemetryTrigger: .channelGap)
            }
        }

        if runPendingFullSync {
            let invitationPending = pending.filter {
                (try? ChannelId(cid: $0)).map { bootstrapQueue.needsInvitationSync($0) } == true
            }
            if !invitationPending.isEmpty {
                syncLock.lock()
                pendingChannelSyncCids.formUnion(invitationPending)
                syncLock.unlock()
            }
            if queuedFullCoalesced > 0 {
                syncLock.lock()
                throttleCoalescedCount += queuedFullCoalesced
                syncLock.unlock()
            }
            log.debug("[E2eSync] Draining coalesced full sync", subsystems: .mls)
            performE2eSyncNow(
                trigger: "coalesced_full_sync",
                telemetryTrigger: queuedFullTrigger ?? syncStartupTelemetry?.startupSyncTrigger() ?? .manualRefresh,
                completion: {
                    pendingCompletions.forEach { $0() }
                }
            )
            return
        }
        guard !pending.isEmpty else {
            pendingCompletions.forEach { $0() }
            scheduleAutoHealIfNeeded(owner: owner)
            return
        }
        log.debug("[E2eSync] Draining \(pending.count) queued channel sync(s)", subsystems: .mls)
        runSync(
            forCidStrings: pending,
            telemetryTrigger: queuedChannelTrigger ?? .channelGap,
            coalescedCount: queuedChannelCoalesced,
            completion: {
                pendingCompletions.forEach { $0() }
            }
        )
    }

    /// Old clients acknowledged unknown caption events; merely fetching after their cursor
    /// cannot rediscover the missing cache. Repair retained, current versions after catch-up.
    private func recoverSkippedCaptionUpdates(in cid: ChannelId) {
        let groupCid = mlsGroupCid(for: cid).rawValue
        let assertOwner = captureRetainedHistoryOwner()
        let operation = BlockOperation { [weak self] in
            guard let self else { return }
            do {
                try assertOwner()
                guard let accountId = self.mlsClient.userId else { return }
                let events = try self.durableInboxStore.skippedCaptionUpdates(accountId: accountId, scopeCid: groupCid)
                for event in events {
                    guard case .messageUpdated(let update) = event.event,
                          let bytes = update.message.encryptedData,
                          update.message.groupGeneration == self.groupGeneration(for: cid) else { continue }
                    do {
                        try assertOwner()
                        do {
                            try self.reDecryptUpdatedMessageSync(messageId: update.message.id, encryptedData: Data(bytes),
                                cid: cid, receiveSource: .scopeSync, expectedEnvelope: update.message.e2eeReceivedEnvelope)
                        } catch {
                            // Later Android sends can age a skipped edit out of the live receiver
                            // ratchet. Use only our existing device-local epoch checkpoint; verify
                            // membership/AAD and publish cache without changing provider or cursors.
                            guard let epoch = update.message.mlsEpoch.flatMap(UInt64.init(exactly:)),
                                  let local = try self.archiveRecovery?.localCheckpoint(cid: groupCid,
                                      generation: UInt64(update.message.groupGeneration), epoch: epoch) else {
                                MlsIncomingTrace.record(.captionCheckpointMissing, uuid: update.message.id,
                                    ciphertext: Data(bytes))
                                throw error
                            }
                            var archive = local.archive
                            defer { archive.resetBytes(in: 0..<archive.count) }
                            let recovered = try self.mlsClient.decryptArchivedApplication(cid: groupCid,
                                generation: UInt64(update.message.groupGeneration), archive: archive,
                                snapshot: local.snapshot, ciphertext: Data(bytes))
                            let members = try JSONDecoder().decode(E2eeArchiveWire.self, from: local.snapshot)["members"].array
                            guard recovered.epoch == epoch, members.contains(where: {
                                $0["leaf_index"].number == UInt64(recovered.senderIndex)
                                    && $0["user_id"].string == update.message.user.id
                            }) else { throw E2eeArchiveError.invalidData }
                            let payload = try self.validatedPayload(recovered.payload, processedAAD: recovered.aad,
                                messageId: update.message.id, cid: cid, expectedEnvelope: update.message.e2eeReceivedEnvelope)
                            try assertOwner()
                            try self.database.writeAndWait { session in
                                guard let row = session.message(id: update.message.id), row.encryptedData == Data(bytes),
                                      row.channel?.cid == cid.rawValue else { throw E2eeArchiveError.invalidData }
                                try session.saveMessageDecrypt(payload: payload, messageId: row.id,
                                    ciphertextHash: Data(SHA256.hash(data: Data(bytes))))
                                row.text = payload.text
                            }
                            self.e2eeAttachmentReceiveCoordinator.hydratePreviews(payload: payload,
                                messageId: update.message.id, cid: cid, source: .replayRecovery)
                            MlsIncomingTrace.record(.captionCheckpointRestored, uuid: update.message.id,
                                ciphertext: Data(bytes))
                        }
                        try assertOwner()
                        try self.durableInboxStore.markSkippedCaptionUpdateRepaired(accountId: accountId,
                            scopeCid: groupCid, envelope: event)
                    } catch {
                        MlsIncomingTrace.record(.decryptFailed, uuid: update.message.id, ciphertext: Data(bytes), error: error)
                    }
                }

            } catch {
                log.error("[E2eSync] state=caption_repair_failed " + PrivacySafeLogMetadata.errorFields(error), subsystems: .mls)
            }
        }
        operation.queuePriority = .low
        enqueueGroupOperation(operation, cidString: groupCid)
    }

    private func abortSync() {
        syncLock.lock()
        isSyncing = false
        pendingFullSyncAfterCurrent = false
        fullSyncQueuedOnThrottle = false
        activeSyncCoalescedCount = 0
        activeSyncEnqueuedAtMs = nil
        pendingFullSyncTrigger = nil
        pendingFullSyncCoalescedCount = 0
        pendingChannelSyncTrigger = nil
        pendingChannelSyncCoalescedCount = 0
        throttleCoalescedCount = 0
        throttleQueuedAtMs = nil
        recentlyExternalJoinedScopes.removeAll()
        activeSyncCids.removeAll()
        activeSyncCompletions.removeAll()
        pendingInitialSyncCursorBatches.removeAll()
        deferredSyncCursors.removeAll()
        let droppedPrefetch = prefetchedSyncChunk
        prefetchedSyncChunk?.waitingConsumer = nil
        prefetchedSyncChunk = nil
        publishedCompletedSyncScopes.removeAll()
        pendingChannelSyncCids.removeAll()
        pendingSyncCompletions.removeAll()
        syncLock.unlock()
        droppedPrefetch?.telemetryContext?.handle.finish(result: .cancelled, returnedEvents: 0)
        droppedPrefetch?.scopeSyncSpan?.end()
        finalizeAllPendingSyncPageTelemetryRuns(overrideResult: nil)
    }
    
    /// Enqueues each event for one channel onto `MlsMutationExecutor` as its own
    /// low-priority operation, in server order.
    ///
    /// Splitting per event (rather than processing the whole channel in one operation) keeps
    /// the queue responsive while a sync is in flight: a high-priority foreground decrypt or a
    /// send only has to wait for the single event currently executing — not the entire
    /// channel's backlog. Per-channel ordering (protocol messages before the application
    /// messages that depend on them) is preserved by chaining each event to the previous one
    /// for the same channel via an operation dependency.
    private func processE2eSyncEvents(_ events: [E2eSyncEventEnvelope], cid: ChannelId, cidString: String) {
        // Events are already persisted by `persistPage`. Never enqueue that page directly: an
        // older durable prefix may exist after a crash or a WebSocket race. The scheduler always
        // reloads and drains the canonical durable prefix, bounded to 100 envelopes.
        scheduleDurableDrain(cid: cid, cidString: cidString)
    }

    /// Persists Option A terminal unavailability (`e2eeTerminalStateRaw = 1`) in a single Core Data
    /// transaction so `NSFetchedResultsController` immediately renders `"Tin nhắn mã hoá không khả dụng"`
    /// and preserves it across cold restarts. Already-decrypted rows are never downgraded.
    func markMessagesTerminallyUnavailable(_ messageIds: [MessageId]) {
        let uniqueIds = Set(messageIds)
        guard !uniqueIds.isEmpty else { return }
        do {
            try database.writeAndWait { session in
                guard let context = session as? NSManagedObjectContext else { return }
                let messages = try MessageDTO.load(ids: uniqueIds, context: context)
                var newestTerminalByChannelCid: [String: MessageDTO] = [:]
                for (_, dto) in messages {
                    guard dto.encryptedData != nil,
                          dto.decryptedMessage == nil,
                          dto.deletedAt == nil,
                          !dto.isHardDeleted,
                          dto.type != MessageType.deleted.rawValue else { continue }
                    if dto.e2eeTerminalState != .terminalUnavailable {
                        dto.e2eeTerminalState = .terminalUnavailable
                        dto.prepareDefaultSortKeyIfNeeded()
                        if let channel = dto.channel,
                           MessageDTO.isEligibleChannelPreview(dto, cid: channel.cid, context: context) {
                            let existing = newestTerminalByChannelCid[channel.cid]
                            let candidateDate = (dto.locallyCreatedAt ?? dto.createdAt).bridgeDate
                            let existingDate = existing.map { ($0.locallyCreatedAt ?? $0.createdAt).bridgeDate } ?? .distantPast
                            if candidateDate >= existingDate {
                                newestTerminalByChannelCid[channel.cid] = dto
                            }
                        }
                    }
                }
                for (_, newest) in newestTerminalByChannelCid {
                    context.promoteChannelPreviewIfNewer(newest)
                }
            }
        } catch {
            log.warning(
                "[E2E] state=mark_terminal_unavailable_failed count=\(uniqueIds.count) "
                    + PrivacySafeLogMetadata.errorFields(error),
                subsystems: .mls
            )
        }
    }

    private func clearPendingLkgCoalescing(for scopeCid: String) {
        durableApplyLock.lock()
        pendingLkgDecryptedCountByScope.removeValue(forKey: scopeCid)
        pendingLkgCursorByScope.removeValue(forKey: scopeCid)
        durableApplyLock.unlock()
    }

    private func recordBatchDecryptForCoalescedLkg(
        scopeCid: String,
        group: Group,
        decryptedCount: Int,
        cursor: MlsLkgCursorSnapshot?
    ) {
        guard decryptedCount > 0 else { return }
        durableApplyLock.lock()
        let updatedCount = (pendingLkgDecryptedCountByScope[scopeCid] ?? 0) + decryptedCount
        if let cursor {
            pendingLkgCursorByScope[scopeCid] = cursor
        }
        let shouldCaptureNow = updatedCount >= Self.lkgCoalesceMessageThreshold
        let captureCursor: MlsLkgCursorSnapshot?
        if shouldCaptureNow {
            pendingLkgDecryptedCountByScope[scopeCid] = 0
            captureCursor = pendingLkgCursorByScope.removeValue(forKey: scopeCid) ?? cursor
        } else {
            pendingLkgDecryptedCountByScope[scopeCid] = updatedCount
            captureCursor = nil
        }
        durableApplyLock.unlock()

        if shouldCaptureNow {
            lkgBackupQueue.async { [weak self] in
                guard let self, let loadedGroup = try? self.mlsClient.loadGroup(with: scopeCid) else { return }
                self.mlsClient.captureVerifiedLkgBackup(
                    cid: scopeCid,
                    group: loadedGroup,
                    cursor: captureCursor,
                    trigger: "scope_catchup_500"
                )
            }
        }
    }

    private func flushCoalescedLkgBackupOnScopeDrain(scopeCid: String) {
        durableApplyLock.lock()
        let pendingCount = pendingLkgDecryptedCountByScope.removeValue(forKey: scopeCid) ?? 0
        let pendingCursor = pendingLkgCursorByScope.removeValue(forKey: scopeCid)
        durableApplyLock.unlock()
        guard pendingCount > 0 else { return }
        lkgBackupQueue.async { [weak self] in
            guard let self, let loadedGroup = try? self.mlsClient.loadGroup(with: scopeCid) else { return }
            self.mlsClient.captureVerifiedLkgBackup(
                cid: scopeCid,
                group: loadedGroup,
                cursor: pendingCursor,
                trigger: "scope_drain_complete"
            )
        }
    }

    private struct ParallelApplicationCandidate {
        let envelope: E2eSyncEventEnvelope
        let data: E2eSyncApplicationData
        let targetCid: ChannelId
        let ciphertext: Data
    }

    private struct ParallelDecryptedItem {
        let candidate: ParallelApplicationCandidate
        let payload: E2ePayload
        let ciphertextHash: Data
    }

    private struct ParallelStageBScopePayload {
        let accountId: String
        let cid: ChannelId
        let cidString: String
        let effectiveCid: ChannelId
        let group: Group
        let decryptedItems: [ParallelDecryptedItem]
        let validationFailures: [(ParallelApplicationCandidate, Error)]
        let terminalCryptoFailures: [(ParallelApplicationCandidate, String, String)]
        let onBlocked: () -> Void

        var hasRatchetMutation: Bool {
            !decryptedItems.isEmpty || !validationFailures.isEmpty
        }

        var totalHandledCount: Int {
            decryptedItems.count + validationFailures.count + terminalCryptoFailures.count
        }
    }

    static func classifyNonMutatingTerminalBatchDecryptFailure(
        errorCode: String?,
        errorMessage: String?,
        localEpoch: UInt64,
        incomingEpoch: Int64?
    ) -> (isTerminal: Bool, category: String) {
        let code = (errorCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let msg = errorMessage ?? ""
        let combined = "\(code) \(msg)"
        if code == "MessageAlreadyConsumed"
            || code == "SecretReuseError"
            || combined.contains("SecretReuseError")
            || combined.contains("MessageAlreadyConsumed")
            || combined.contains("already_consumed")
            || combined.contains("requested secret was deleted")
        {
            return (true, "already_consumed")
        }
        if code == "CannotDecryptOwnMessage" || combined.contains("CannotDecryptOwnMessage") {
            return (true, "cannot_decrypt_own_message")
        }
        if code == "NoPastEpochData"
            || code == "EpochTooOld"
            || combined.contains("NoPastEpochData")
            || combined.contains("EpochTooOld")
        {
            return (true, "past_epoch_unavailable")
        }
        if code == "DeserializationError" || code == "DeserializationException" {
            return (true, "malformed_ciphertext")
        }
        // Only classify TooDistantInThePast / WrongEpoch / CryptoError / InvalidSignature as
        // in-batch terminal when strictly older than localEpoch so same-epoch TooDistantInThePast
        // still routes through bounded same-epoch LKG self-rescue when eligible.
        if let incomingEpoch, incomingEpoch >= 0, UInt64(incomingEpoch) < localEpoch {
            if code == "TooDistantInThePast"
                || code == "WrongEpoch"
                || code == "InvalidMessage"
                || code == "InvalidSignature"
                || code == "CryptoError"
                || code == "AeadDecryptionError"
                || combined.contains("TooDistantInThePast")
                || combined.contains("Generation is too old")
            {
                return (true, "past_epoch_unavailable")
            }
        }
        return (false, "apply_failed")
    }

    func scheduleDurableDrain(
        cid: ChannelId,
        cidString: String,
        resetProtocolBlock: Bool = false
    ) {
        guard let accountId = mlsClient.userId else { return }
        let drainKey = "\(accountId)|\(cidString)"
        durableApplyLock.lock()
        if resetProtocolBlock {
            blockedDurableScopes.remove(cidString)
            awaitingWelcomeSyncScopes.remove(drainKey)
        }
        guard scheduledDurableDrains.insert(drainKey).inserted else {
            durableApplyLock.unlock()
            return
        }
        durableApplyLock.unlock()

        enqueueScheduledDurableDrainTurn(
            cid: cid,
            cidString: cidString,
            accountId: accountId,
            drainKey: drainKey
        )
    }

    private func enqueueScheduledDurableDrainTurn(
        cid: ChannelId,
        cidString: String,
        accountId: String,
        drainKey: String
    ) {
        let effectiveCid = mlsGroupCid(for: cid)
        let effectiveCidString = effectiveCid.rawValue
        readinessLock.lock()
        let isForegroundDrain = activeBootstrapCid == cidString || activeBootstrapCid == effectiveCidString
        readinessLock.unlock()

        let admitted = parallelSyncScheduler.enqueueScope(
            effectiveCidString,
            queueKey: drainKey,
            isPriority: isForegroundDrain
        ) { [weak self] lease, effectivePriority in
            guard let self else {
                lease.release()
                return
            }
            self.runParallelDurableDrainStageA(
                cid: cid,
                cidString: cidString,
                effectiveCid: effectiveCid,
                accountId: accountId,
                drainKey: drainKey,
                lease: lease,
                isPriority: effectivePriority
            )
        }
        if !admitted {
            completeDurableDrain(drainKey: drainKey)
        }
    }

    private func completeDurableDrain(drainKey: String) {
        durableApplyLock.lock()
        scheduledDurableDrains.remove(drainKey)
        let waiters = durableDrainWaiters.removeValue(forKey: drainKey) ?? []
        durableApplyLock.unlock()

        for waiter in waiters {
            waiter()
        }
    }

    private func whenDurableDrainsSettle(
        drainKeys: Set<String>,
        completion: @escaping () -> Void
    ) {
        guard !drainKeys.isEmpty else {
            completion()
            return
        }
        durableApplyLock.lock()
        if let pendingKey = drainKeys.first(where: { scheduledDurableDrains.contains($0) }) {
            durableDrainWaiters[pendingKey, default: []].append { [weak self] in
                self?.whenDurableDrainsSettle(drainKeys: drainKeys, completion: completion)
            }
            durableApplyLock.unlock()
            return
        }
        durableApplyLock.unlock()
        completion()
    }

    private func finishDurableDrainTurn(
        drainKey: String,
        cid: ChannelId,
        cidString: String,
        scheduleNext: Bool
    ) {
        if scheduleNext, let accountId = mlsClient.userId {
            // Keep `drainKey` continuously present in `scheduledDurableDrains` across
            // multi-turn continuations so event-driven waiters never see a false settled gap.
            durableApplyLock.lock()
            let stillScheduled = scheduledDurableDrains.contains(drainKey)
            durableApplyLock.unlock()
            if stillScheduled {
                enqueueScheduledDurableDrainTurn(
                    cid: cid,
                    cidString: cidString,
                    accountId: accountId,
                    drainKey: drainKey
                )
                return
            }
        }
        completeDurableDrain(drainKey: drainKey)
    }

    /// Wave 2 Stage A worker turn (runs concurrently across `K = 1...4` workers for distinct scopes
    /// while holding `ScopeLease(effectiveCid)`):
    /// 1. Handles empty drain (coalesced LKG flush) & Fast Path A (`.preJoinHistorical` / `.pendingGroup`).
    /// 2. For contiguous decryptable `.application` runs (up to 64 messages), runs lock-free
    ///    `Group.decryptApplicationBatchDeferred(msgs:)` + payload decode + AAD validation + SHA-256
    ///    in RAM without touching the global `Provider` lock, then transfers `lease` to Stage B!
    /// 3. For non-application / handshake / commit / cached-replay / index-0 crypto failures, transfers
    ///    `lease` directly to `mutationExecutor.enqueuePreLeased` for exact serial execution!
    private func runParallelDurableDrainStageA(
        cid: ChannelId,
        cidString: String,
        effectiveCid: ChannelId,
        accountId: String,
        drainKey: String,
        lease: MlsScopeLeaseCoordinator.Lease,
        isPriority: Bool
    ) {
        durableApplyLock.lock()
        let blocked = blockedDurableScopes.contains(cidString)
        durableApplyLock.unlock()
        guard !blocked else {
            lease.release()
            finishDurableDrainTurn(drainKey: drainKey, cid: cid, cidString: cidString, scheduleNext: false)
            return
        }

        do {
            _ = mlsClient.recoverPendingReceiveCheckpoint(cid: effectiveCid.rawValue)
            let events = try durableInboxStore.loadPendingPrefix(
                accountId: accountId,
                scopeCid: cidString,
                limit: 128
            )
            guard !events.isEmpty else {
                flushCoalescedLkgBackupOnScopeDrain(scopeCid: effectiveCid.rawValue)
                drainDeferredRealtimeScopeIfReady(cidString)
                lease.release()
                finishDurableDrainTurn(drainKey: drainKey, cid: cid, cidString: cidString, scheduleNext: false)
                return
            }

            let firstDecryptableEpoch = firstDecryptableEpoch(for: effectiveCid)
            let welcomeBoundary = try installedGenerationWelcomeBoundary(for: cidString)
            let joinBoundary = try welcomeBoundary ?? durableInboxStore.localJoinBoundary(
                accountId: accountId,
                scopeCid: cidString
            )
            let awaitingBoundary = try durableInboxStore.localJoinReceiptProof(
                accountId: accountId,
                scopeCid: cidString
            )?.status == .merged && joinBoundary == nil && welcomeBoundary == nil

            let loadedGroup = try? mlsClient.loadGroup(with: effectiveCid.rawValue)
            let groupLoaded = loadedGroup != nil
            let localGeneration = Int(mlsClient.loadGenerationMarker(cid: effectiveCid.rawValue)?.generation ?? 0)

            // Fast Path A: contiguous non-cryptographic `.preJoinHistorical` / `.pendingGroup` run.
            var nonCryptoBatch: [(E2eSyncEventEnvelope, E2eeApplicationDisposition)] = []
            var cursor = 0
            while cursor < events.count && nonCryptoBatch.count < 100 {
                let env = events[cursor]
                switch env.event {
                case .application(let data) where !data.isSystemMessage && data.groupGeneration == localGeneration:
                    let action = E2eeApplicationEpochAction.resolve(
                        envelope: env,
                        messageEpoch: data.mlsEpoch,
                        firstDecryptableEpoch: firstDecryptableEpoch,
                        joinBoundary: joinBoundary,
                        awaitingExternalCommitBoundary: awaitingBoundary,
                        hasGroup: groupLoaded
                    )
                    switch action {
                    case .preJoinHistorical:
                        nonCryptoBatch.append((env, .preJoinHistorical))
                        cursor += 1
                    case .pendingGroup:
                        nonCryptoBatch.append((env, .pendingGroup))
                        cursor += 1
                    case .decrypt:
                        cursor = events.count
                    }
                case .messageUpdated(let data) where data.message.encryptedData != nil && !groupLoaded:
                    let targetCid = data.message.cid ?? data.cid ?? cid
                    if targetCid == cid || (targetCid.type == .topic && mlsGroupCid(for: targetCid) == effectiveCid) {
                        nonCryptoBatch.append((env, .pendingGroup))
                        cursor += 1
                    } else {
                        cursor = events.count
                    }
                default:
                    cursor = events.count
                }
            }
            if !nonCryptoBatch.isEmpty {
                do {
                    let nonCryptoDbStart = syncStartupTelemetry?.nowMs()
                    try durableInboxStore.markApplicationDispositionsAndApplied(
                        accountId: accountId,
                        scopeCid: cidString,
                        applications: nonCryptoBatch
                    )
                    let preJoinIds: [MessageId] = nonCryptoBatch.compactMap { env, disposition in
                        guard disposition == .preJoinHistorical,
                              case .application(let data) = env.event else { return nil }
                        return data.id
                    }
                    if !preJoinIds.isEmpty {
                        markMessagesTerminallyUnavailable(preJoinIds)
                    }
                    if let nonCryptoDbStart, let now = syncStartupTelemetry?.nowMs() {
                        addSyncDrainTimings(drainKey: drainKey, dbPersistMs: now - nonCryptoDbStart)
                    }
                    durableApplyLock.lock()
                    awaitingWelcomeSyncScopes.remove(drainKey)
                    durableApplyLock.unlock()
                    lease.release()
                    finishDurableDrainTurn(drainKey: drainKey, cid: cid, cidString: cidString, scheduleNext: true)
                    return
                } catch let E2eeDurableInboxError.outOfOrderApply(expected, actual) where expected != actual {
                    lease.release()
                    finishDurableDrainTurn(drainKey: drainKey, cid: cid, cidString: cidString, scheduleNext: true)
                    return
                } catch {
                    // Fall through to serial path below for exact error/repair classification.
                }
            }

            // Stage A Fast Path B: contiguous decryptable `.application` run (up to 128 messages).
            if let group = loadedGroup {
                var candidates: [ParallelApplicationCandidate] = []
                candidates.reserveCapacity(128)
                var scan = 0
                while scan < events.count && candidates.count < 128 {
                    let env = events[scan]
                    guard case .application(let data) = env.event,
                          !data.isSystemMessage,
                          data.groupGeneration == localGeneration,
                          let mlsCiphertext = data.mlsCiphertext else { break }
                    let action = E2eeApplicationEpochAction.resolve(
                        envelope: env,
                        messageEpoch: data.mlsEpoch,
                        firstDecryptableEpoch: firstDecryptableEpoch,
                        joinBoundary: joinBoundary,
                        awaitingExternalCommitBoundary: awaitingBoundary,
                        hasGroup: true
                    )
                    guard case .decrypt = action else { break }
                    let targetCid = data.cid.flatMap { try? ChannelId(cid: $0) } ?? cid
                    let cipherData = Data(mlsCiphertext)
                    // Only own messages (or sender-absent payloads) can have a pre-stored durable own plaintext.
                    // Skipping peer messages eliminates 5,000 serialized `e2eReadContext.refreshAllObjects()` stalls.
                    if (data.user == nil || data.user?.id == accountId),
                       durableOwnPlaintext(messageId: data.id, ciphertext: cipherData, cid: targetCid) != nil {
                        break
                    }
                    candidates.append(ParallelApplicationCandidate(
                        envelope: env,
                        data: data,
                        targetCid: targetCid,
                        ciphertext: cipherData
                    ))
                    scan += 1
                }

                if !candidates.isEmpty {
                    let candidateIds = candidates.map(\.data.id)
                    var existingDecryptIds = Set<String>()
                    e2eReadContext.performAndWait {
                        let req = NSFetchRequest<MessageDecryptDTO>(entityName: MessageDecryptDTO.entityName)
                        req.predicate = NSPredicate(format: "messageId IN %@", candidateIds)
                        if let rows = try? self.e2eReadContext.fetch(req) {
                            existingDecryptIds = Set(rows.map(\.messageId))
                        }
                    }
                    var uncachedCount = 0
                    while uncachedCount < candidates.count && !existingDecryptIds.contains(candidates[uncachedCount].data.id) {
                        uncachedCount += 1
                    }

                    if uncachedCount > 0 {
                        let batchCandidates = Array(candidates.prefix(uncachedCount))
                        for item in batchCandidates {
                            MlsIncomingTrace.record(.decryptStarted, uuid: item.data.id, ciphertext: item.ciphertext)
                        }
                        let groupEpoch = group.epoch()
                        var decryptedItems: [ParallelDecryptedItem] = []
                        decryptedItems.reserveCapacity(batchCandidates.count)
                        var validationFailures: [(ParallelApplicationCandidate, Error)] = []
                        var terminalCryptoFailures: [(ParallelApplicationCandidate, String, String)] = []
                        let decoder = JSONDecoder()

                        // Keep the SAME loaded `Group` open across non-mutating terminal errors
                        // (`SecretReuseError` / `MessageAlreadyConsumed` / past-epoch errors) so
                        // the entire scope batch completes in ONE Stage A pass without falling out
                        // to `60 ms/msg` serial `MlsMutationExecutor`!
                        let stageACryptoStart = syncStartupTelemetry?.nowMs()
                        var offset = 0
                        while offset < batchCandidates.count {
                            let sliceCiphertexts = batchCandidates[offset...].map(\.ciphertext)
                            guard let batchOutput = try? mlsClient.decryptApplicationBatchDeferred(
                                ciphertexts: sliceCiphertexts,
                                in: group
                            ) else {
                                break
                            }
                            for (relIdx, processed) in batchOutput.messages.enumerated() {
                                let item = batchCandidates[offset + relIdx]
                                MlsIncomingTrace.record(.decryptSucceeded, uuid: item.data.id, ciphertext: item.ciphertext)
                                do {
                                    guard processed.messageType == .applicationMessage else {
                                        throw ClientError.Unexpected("Expected an MLS application message.")
                                    }
                                    guard let content = processed.content else {
                                        throw ClientError.Unexpected("Decrypt message failed: content not found.")
                                    }
                                    let rawPayload = try decoder.decode(E2ePayload.self, from: content)
                                    let validated = try E2eeArchiveMessageValidator.validate(
                                        rawPayload,
                                        processedAAD: processed.aad,
                                        messageId: item.data.id,
                                        cid: item.targetCid.rawValue,
                                        groupCid: effectiveCid.rawValue,
                                        expectedEnvelope: item.data.e2eeReceivedEnvelope
                                    )
                                    let hash = Data(SHA256.hash(data: item.ciphertext))
                                    decryptedItems.append(ParallelDecryptedItem(
                                        candidate: item,
                                        payload: validated,
                                        ciphertextHash: hash
                                    ))
                                } catch {
                                    MlsIncomingTrace.record(.decryptFailed, uuid: item.data.id, ciphertext: item.ciphertext, error: error)
                                    validationFailures.append((item, error))
                                }
                            }
                            offset += batchOutput.messages.count
                            if let failure = batchOutput.failure {
                                guard offset < batchCandidates.count else { break }
                                let failedItem = batchCandidates[offset]
                                let classification = Self.classifyNonMutatingTerminalBatchDecryptFailure(
                                    errorCode: failure.errorCode,
                                    errorMessage: failure.errorMessage,
                                    localEpoch: groupEpoch,
                                    incomingEpoch: failedItem.data.mlsEpoch
                                )
                                if classification.isTerminal {
                                    let detailText = "\(failure.errorCode ?? "unknown"): \(failure.errorMessage ?? "")"
                                    MlsIncomingTrace.record(
                                        .decryptFailed,
                                        uuid: failedItem.data.id,
                                        ciphertext: failedItem.ciphertext,
                                        error: MlsError.MessageAlreadyConsumed(message: detailText)
                                    )
                                    terminalCryptoFailures.append((failedItem, classification.category, detailText))
                                    offset += 1
                                    continue
                                }
                                break
                            } else {
                                break
                            }
                        }

                        if let stageACryptoStart, let now = syncStartupTelemetry?.nowMs() {
                            addSyncDrainTimings(drainKey: drainKey, cryptoApplyMs: now - stageACryptoStart)
                        }

                        let totalHandled = decryptedItems.count + validationFailures.count + terminalCryptoFailures.count
                        if totalHandled > 0 {
                            var scopeBlockedInStageB = false
                            let stageBPayload = ParallelStageBScopePayload(
                                accountId: accountId,
                                cid: cid,
                                cidString: cidString,
                                effectiveCid: effectiveCid,
                                group: group,
                                decryptedItems: decryptedItems,
                                validationFailures: validationFailures,
                                terminalCryptoFailures: terminalCryptoFailures,
                                onBlocked: { scopeBlockedInStageB = true }
                            )
                            let entry = MlsParallelSyncScheduler.StageBEntry(
                                scopeCid: effectiveCid.rawValue,
                                lease: lease,
                                messageCount: totalHandled,
                                isPriority: isPriority,
                                payload: stageBPayload,
                                onAfterCommit: { [weak self] in
                                    guard let self else { return }
                                    self.finishDurableDrainTurn(
                                        drainKey: drainKey,
                                        cid: cid,
                                        cidString: cidString,
                                        scheduleNext: !scopeBlockedInStageB
                                    )
                                }
                            )
                            parallelSyncScheduler.submitStageB(entry)
                            return
                        }
                    }
                }
            }

            // Non-application event (Commit/Welcome/ExternalCommit/Metadata), cached replay,
            // own plaintext, or index-0 crypto error: transfer the held lease to MlsMutationExecutor
            // so the exact serial Wave 1 single-event path runs cleanly without re-acquiring the lease.
            let priority: Operation.QueuePriority = isPriority ? .high : .low
            mutationExecutor.enqueuePreLeased(
                priority: priority,
                work: { [weak self] in
                    guard let self else {
                        lease.release()
                        return
                    }
                    let scheduleNext = self.runSerialDurableDrainTurn(
                        cid: cid,
                        cidString: cidString,
                        accountId: accountId,
                        drainKey: drainKey
                    )
                    lease.release()
                    self.finishDurableDrainTurn(
                        drainKey: drainKey,
                        cid: cid,
                        cidString: cidString,
                        scheduleNext: scheduleNext
                    )
                },
                onCancel: { [weak self] in
                    lease.release()
                    self?.finishDurableDrainTurn(
                        drainKey: drainKey,
                        cid: cid,
                        cidString: cidString,
                        scheduleNext: false
                    )
                }
            )
        } catch {
            blockDurableScope(cidString, eventId: nil, error: error)
            lease.release()
            finishDurableDrainTurn(drainKey: drainKey, cid: cid, cidString: cidString, scheduleNext: false)
        }
    }

    /// Serial durable drain turn executed on `MlsMutationExecutor` (while holding `ScopeLease`)
    /// for protocol commits, welcomes, external join finalization, metadata, cached replays, and
    /// index-0 application decryption failures (LKG self-rescue + Option A terminal quarantine).
    private func runSerialDurableDrainTurn(
        cid: ChannelId,
        cidString: String,
        accountId: String,
        drainKey: String
    ) -> Bool {
        durableApplyLock.lock()
        let blocked = blockedDurableScopes.contains(cidString)
        durableApplyLock.unlock()
        guard !blocked else { return false }

        do {
            var attempts = 0
            var observedPredecessors = Set<String>()
            while attempts < 100 {
                let events = try durableInboxStore.loadPendingPrefix(
                    accountId: accountId,
                    scopeCid: cidString,
                    limit: 100 - attempts
                )
                guard !events.isEmpty else {
                    flushCoalescedLkgBackupOnScopeDrain(scopeCid: mlsGroupCid(for: cid).rawValue)
                    drainDeferredRealtimeScopeIfReady(cidString)
                    return false
                }
                var prefixChanged = false
                var index = 0
                while index < events.count {
                    // After handling the leading serial item(s), hand back to parallel Stage A
                    // whenever a contiguous uncached `.application` run is next (if K > 1).
                    if index > 0, parallelSyncScheduler.maxDecryptWorkers > 1 {
                        if case .application(let app) = events[index].event, !app.isSystemMessage {
                            return true
                        }
                    }
                    let event = events[index]
                    index += 1
                    attempts += 1
                    let serialStart = syncStartupTelemetry?.nowMs()
                    let outcome = applyDurableEvent(event, accountId: accountId, cid: cid, cidString: cidString)
                    if let serialStart, let now = syncStartupTelemetry?.nowMs() {
                        let elapsed = now - serialStart
                        switch event.event {
                        case .protocol, .application:
                            addSyncDrainTimings(drainKey: drainKey, cryptoApplyMs: elapsed)
                        case .messageUpdated(let update) where update.message.encryptedData != nil:
                            addSyncDrainTimings(drainKey: drainKey, cryptoApplyMs: elapsed)
                        default:
                            addSyncDrainTimings(drainKey: drainKey, dbPersistMs: elapsed)
                        }
                    }
                    switch outcome {
                    case .applied:
                        durableApplyLock.lock()
                        awaitingWelcomeSyncScopes.remove(drainKey)
                        durableApplyLock.unlock()
                    case .awaitingWelcomeAdmission:
                        durableApplyLock.lock()
                        let shouldSync = awaitingWelcomeSyncScopes.insert(drainKey).inserted
                        durableApplyLock.unlock()
                        if shouldSync {
                            performE2eChannelSync(cid: cid, telemetryTrigger: .channelGap)
                        }
                        return false
                    case .blocked:
                        return false
                    case .prefixChanged(let predecessor):
                        guard observedPredecessors.insert(predecessor).inserted else {
                            throw E2eeDurableInboxError.outOfOrderApply(
                                expectedEventId: predecessor,
                                actualEventId: event.eventId
                            )
                        }
                        prefixChanged = true
                    }
                    if prefixChanged { break }
                }
                if prefixChanged { continue }
                return true
            }
            return true
        } catch {
            blockDurableScope(cidString, eventId: nil, error: error)
            return false
        }
    }

    /// Wave 2 Stage B Single Serial Committer (runs on `MlsMutationExecutor` holding all leases
    /// for the micro-batch):
    /// 1. ONE bulk Core Data transaction (2 `IN %@` prefetches for all messages across all scopes in
    ///    the micro-batch + single channel preview promotion per channel + `plaintextPersisted = true`).
    ///    If Core Data fails, NEVER calls `saveStatesBatch` so OpenMLS SQLite ratchets stay untouched.
    /// 2. ONE `mlsClient.saveStatesBatch(of: mutatedGroups)` SQLite WAL `SAVEPOINT` across all
    ///    mutated groups in the micro-batch (with pre-save receive checkpoints & rollback on error).
    /// 3. Durable inbox cursor advance + post-decrypt validation failure persistence + coalesced LKG.
    /// 4. Post-commit preview hydration, `encryptedMessageStates` reset, and contiguous `msg_seq`.
    private func commitParallelStageBBatch(_ entries: [MlsParallelSyncScheduler.StageBEntry]) {
        let scopes = entries.compactMap { $0.payload as? ParallelStageBScopePayload }
        guard !scopes.isEmpty else { return }

        var allMessageIds = Set<String>()
        var totalDecryptedCount = 0
        for scope in scopes {
            totalDecryptedCount += scope.decryptedItems.count
            for item in scope.decryptedItems {
                allMessageIds.insert(item.candidate.data.id)
            }
        }

        // 1. Bulk Core Data upsert for ALL decrypted plaintexts across ALL scopes in this micro-batch.
        var supersededIdsByScope: [String: Set<String>] = [:]
        if totalDecryptedCount > 0 {
            let stageBDbStart = syncStartupTelemetry?.nowMs()
            do {
                try database.writeAndWait { session in
                    let context = session as? NSManagedObjectContext
                    var prefetchedMessages: [String: MessageDTO]?
                    var prefetchedDecrypts: [String: MessageDecryptDTO]?
                    if let context, !allMessageIds.isEmpty {
                        prefetchedMessages = try MessageDTO.load(ids: allMessageIds, context: context)
                        prefetchedDecrypts = try MessageDecryptDTO.load(messageIds: allMessageIds, context: context)
                    }
                    var newestPreviewByChannelCid: [String: MessageDTO] = [:]

                    for scope in scopes where !scope.decryptedItems.isEmpty {
                        var supersededIds = Set<String>()
                        for item in scope.decryptedItems {
                            let messageId = item.candidate.data.id
                            let message = prefetchedMessages?[messageId] ?? (context == nil ? session.message(id: messageId) : nil)
                            if let incomingUpdatedAt = item.candidate.data.updatedAt,
                               let message,
                               message.deletedAt == nil, !message.isHardDeleted, message.type != "deleted",
                               let existingCipher = message.encryptedData,
                               existingCipher != item.candidate.ciphertext,
                               incomingUpdatedAt > message.updatedAt.bridgeDate {
                                message.encryptedData = item.candidate.ciphertext
                                message.updatedAt = incomingUpdatedAt.bridgeDate
                            }
                            do {
                                let savedDecrypt: MessageDecryptDTO
                                if let context {
                                    savedDecrypt = try context.saveMessageDecrypt(
                                        payload: item.payload,
                                        messageId: messageId,
                                        ciphertextHash: item.ciphertextHash,
                                        prefetchedMessages: prefetchedMessages,
                                        prefetchedDecrypts: prefetchedDecrypts,
                                        promotePreview: false
                                    )
                                    prefetchedDecrypts?[messageId] = savedDecrypt
                                } else {
                                    savedDecrypt = try session.saveMessageDecrypt(
                                        payload: item.payload,
                                        messageId: messageId,
                                        ciphertextHash: item.ciphertextHash
                                    )
                                }
                                if let message {
                                    if message.encryptedData == nil {
                                        message.encryptedData = item.candidate.ciphertext
                                    }
                                    if message.decryptedMessage !== savedDecrypt {
                                        message.decryptedMessage = savedDecrypt
                                    }
                                    message.text = item.payload.text
                                    message.e2eeTerminalStateRaw = E2eeMessageTerminalState.normal.rawValue
                                    message.forwardCid = item.payload.authenticatedMetadata?.forwardCid
                                    message.prepareDefaultSortKeyIfNeeded()
                                    if let context,
                                       let channel = message.channel,
                                       MessageDTO.isEligibleChannelPreview(message, cid: channel.cid, context: context) {
                                        let existing = newestPreviewByChannelCid[channel.cid]
                                        let candidateDate = (message.locallyCreatedAt ?? message.createdAt).bridgeDate
                                        let existingDate = existing.map { ($0.locallyCreatedAt ?? $0.createdAt).bridgeDate } ?? .distantPast
                                        if candidateDate >= existingDate {
                                            newestPreviewByChannelCid[channel.cid] = message
                                        }
                                    }
                                }
                            } catch E2eCachedAttachmentsError.staleCiphertext {
                                supersededIds.insert(messageId)
                            }
                        }
                        if !supersededIds.isEmpty {
                            supersededIdsByScope[scope.cidString] = supersededIds
                        }
                        if let context {
                            let eventIds = scope.decryptedItems.map(\.candidate.envelope.eventId)
                            let req = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
                            req.predicate = NSPredicate(
                                format: "accountId == %@ AND scopeCid == %@ AND eventId IN %@",
                                scope.accountId,
                                scope.cidString,
                                eventIds
                            )
                            try context.fetch(req).forEach { $0.plaintextPersisted = true }
                        }
                    }

                    if let context {
                        for (_, newestMessage) in newestPreviewByChannelCid {
                            context.promoteChannelPreviewIfNewer(newestMessage)
                        }
                    }
                }
            } catch {
                // Layer 4 Durability Order: Core Data failed -> DO NOT call `saveStatesBatch`!
                // Reloading groups on the next turn restores clean unmodified SQLite ratchets.
                for scope in scopes {
                    blockDurableScope(
                        scope.cidString,
                        eventId: scope.decryptedItems.last?.candidate.envelope.eventId,
                        error: error
                    )
                    scope.onBlocked()
                }
                return
            }
            if let stageBDbStart, let now = syncStartupTelemetry?.nowMs() {
                let decryptedScopes = scopes.filter { !$0.decryptedItems.isEmpty }
                let share = (now - stageBDbStart) / Double(max(1, decryptedScopes.count))
                for scope in decryptedScopes {
                    addSyncDrainTimings(drainKey: "\(scope.accountId)|\(scope.cidString)", dbPersistMs: share)
                }
            }
        }

        // 2. Capture pre-save receive checkpoints, then persist ALL ratchet-mutated groups in ONE SQLite WAL SAVEPOINT!
        let handledScopes = scopes.filter { $0.totalHandledCount > 0 }
        let ratchetMutatedScopes = handledScopes.filter(\.hasRatchetMutation)
        var capturedCheckpoints: [String: Bool] = [:]
        if !ratchetMutatedScopes.isEmpty {
            let stateSaveStart = syncStartupTelemetry?.nowMs()
            for scope in ratchetMutatedScopes {
                capturedCheckpoints[scope.effectiveCid.rawValue] = mlsClient.captureReceiveCheckpoint(
                    cid: scope.effectiveCid.rawValue,
                    group: scope.group
                )
            }

            do {
                try mlsClient.saveStatesBatch(of: ratchetMutatedScopes.map(\.group))
            } catch {
                for scope in ratchetMutatedScopes {
                    let scopeRaw = scope.effectiveCid.rawValue
                    var rolledBack = false
                    if capturedCheckpoints[scopeRaw] == true {
                        rolledBack = mlsClient.rollbackReceiveCheckpointIfSafe(
                            cid: scopeRaw,
                            group: scope.group
                        )
                    }
                    if !rolledBack {
                        let lkgOutcome = mlsClient.recoverScopeFromLkgBackup(
                            cid: scopeRaw,
                            expectedGroupId: scope.group.groupId(),
                            reason: "parallel_stage_b_save_failure"
                        )
                        rolledBack = lkgOutcome.restored
                    }
                    log.warning(
                        "[E2eSync] stage=parallel_stage_b_rollback scope=\(scope.cidString) rolled_back=\(rolledBack)",
                        subsystems: .mls
                    )
                    blockDurableScope(
                        scope.cidString,
                        eventId: scope.decryptedItems.last?.candidate.envelope.eventId,
                        error: error
                    )
                    scope.onBlocked()
                }
                return
            }
            if let stateSaveStart, let now = syncStartupTelemetry?.nowMs() {
                let share = (now - stateSaveStart) / Double(max(1, ratchetMutatedScopes.count))
                for scope in ratchetMutatedScopes {
                    addSyncDrainTimings(drainKey: "\(scope.accountId)|\(scope.cidString)", dbPersistMs: share)
                }
            }
        }

        // 3. Advance durable inbox cursors + persist validation/terminal failures + Option A
        //    `MessageDTO.e2eeTerminalState = .terminalUnavailable` across ALL scopes in ONE Core Data transaction!
        let presentation = database.persistentStoreCoordinator.encryptedMessageStates
        var scopesByAccount: [String: [ParallelStageBScopePayload]] = [:]
        for scope in handledScopes {
            scopesByAccount[scope.accountId, default: []].append(scope)
        }

        var applyErrorsByScope: [String: Error] = [:]
        for (accountId, accountScopes) in scopesByAccount {
            var batchInputs: [E2eeDurableInboxStore.BatchScopeApplyInput] = []
            batchInputs.reserveCapacity(accountScopes.count)
            var terminalMessageIds = Set<MessageId>()

            for scope in accountScopes {
                var ordered: [E2eeDurableInboxStore.BatchScopeApplyEntry] = []
                ordered.reserveCapacity(scope.totalHandledCount)
                for item in scope.decryptedItems {
                    ordered.append(.decrypted(item.candidate.envelope))
                }
                for (failedCandidate, validationError) in scope.validationFailures {
                    let category = (validationError as? E2eeSyncApplyError)?.repairCategory ?? "apply_failed"
                    ordered.append(.terminalFailed(
                        envelope: failedCandidate.envelope,
                        category: category,
                        details: String(describing: validationError)
                    ))
                    terminalMessageIds.insert(failedCandidate.data.id)
                }
                for (failedCandidate, category, details) in scope.terminalCryptoFailures {
                    ordered.append(.terminalFailed(
                        envelope: failedCandidate.envelope,
                        category: category,
                        details: details
                    ))
                    terminalMessageIds.insert(failedCandidate.data.id)
                }
                if !scope.validationFailures.isEmpty || !scope.terminalCryptoFailures.isEmpty {
                    ordered.sort {
                        E2eSyncEventEnvelope.canonicalScopeSyncOrder($0.envelope, $1.envelope)
                    }
                }
                batchInputs.append(E2eeDurableInboxStore.BatchScopeApplyInput(
                    scopeCid: scope.cidString,
                    entries: ordered
                ))
            }

            let markAppliedStart = syncStartupTelemetry?.nowMs()
            let accountErrors = durableInboxStore.markBatchScopesApplied(
                accountId: accountId,
                scopes: batchInputs,
                terminalMessageIds: terminalMessageIds
            )
            if let markAppliedStart, let now = syncStartupTelemetry?.nowMs() {
                let share = (now - markAppliedStart) / Double(max(1, accountScopes.count))
                for scope in accountScopes {
                    addSyncDrainTimings(drainKey: "\(scope.accountId)|\(scope.cidString)", dbPersistMs: share)
                }
            }
            for (scopeCid, err) in accountErrors {
                applyErrorsByScope[scopeCid] = err
            }
        }

        for scope in handledScopes {
            let scopeRaw = scope.effectiveCid.rawValue
            let drainKey = "\(scope.accountId)|\(scope.cidString)"
            if let error = applyErrorsByScope[scope.cidString] {
                if case E2eeDurableInboxError.outOfOrderApply(let expected, let actual) = error, expected != actual {
                    // Prefix changed concurrently while in flight; leave unblocked so next turn reloads cleanly.
                    if capturedCheckpoints[scopeRaw] == true {
                        _ = mlsClient.rollbackReceiveCheckpointIfSafe(cid: scopeRaw, group: scope.group)
                    }
                } else {
                    if capturedCheckpoints[scopeRaw] == true {
                        _ = mlsClient.rollbackReceiveCheckpointIfSafe(cid: scopeRaw, group: scope.group)
                    }
                    blockDurableScope(
                        scope.cidString,
                        eventId: scope.decryptedItems.last?.candidate.envelope.eventId
                            ?? scope.terminalCryptoFailures.last?.0.envelope.eventId,
                        error: error
                    )
                    scope.onBlocked()
                }
                continue
            }

            if capturedCheckpoints[scopeRaw] == true {
                mlsClient.commitReceiveCheckpoint(cid: scopeRaw)
            }
            let latestEnvelope = scope.decryptedItems.last?.candidate.envelope
                ?? scope.validationFailures.last?.0.envelope
                ?? scope.terminalCryptoFailures.last?.0.envelope
            let lkgCursor = latestEnvelope.map {
                MlsLkgCursorSnapshot(createdAt: $0.createdAtRaw, eventId: $0.eventId)
            }
            recordBatchDecryptForCoalescedLkg(
                scopeCid: scopeRaw,
                group: scope.group,
                decryptedCount: scope.decryptedItems.count,
                cursor: lkgCursor
            )

            durableApplyLock.lock()
            awaitingWelcomeSyncScopes.remove(drainKey)
            durableApplyLock.unlock()

            // 4. Post-commit preview hydration, terminal presentation state & contiguous msg_seq tracking.
            let supersededIds = supersededIdsByScope[scope.cidString] ?? []
            for item in scope.decryptedItems {
                if !supersededIds.contains(item.candidate.data.id) {
                    let key = EncryptedMessageStateStore.Key(
                        cid: item.candidate.targetCid.rawValue,
                        id: item.candidate.data.id,
                        ciphertext: item.candidate.ciphertext
                    )
                    presentation.set(.encrypted, for: key)
                    e2eeAttachmentReceiveCoordinator.hydratePreviews(
                        payload: item.payload,
                        messageId: item.candidate.data.id,
                        cid: item.candidate.targetCid,
                        source: .scopeSync
                    )
                }
                consumeDeferredRealtimeMsgSeq(messageId: item.candidate.data.id)
                recordRealtimeContiguousMsgSeq(
                    item.candidate.data.canonicalMessageSequence,
                    cid: item.candidate.targetCid,
                    scope: scope.effectiveCid
                )
            }
            for (failedCandidate, _) in scope.validationFailures {
                let key = EncryptedMessageStateStore.Key(
                    cid: failedCandidate.targetCid.rawValue,
                    id: failedCandidate.data.id,
                    ciphertext: failedCandidate.ciphertext
                )
                presentation.set(.unavailable, for: key)
            }
            for (failedCandidate, _, _) in scope.terminalCryptoFailures {
                let key = EncryptedMessageStateStore.Key(
                    cid: failedCandidate.targetCid.rawValue,
                    id: failedCandidate.data.id,
                    ciphertext: failedCandidate.ciphertext
                )
                presentation.set(.unavailable, for: key)
            }
        }
    }

    private enum DurableApplyOutcome {
        case applied
        case awaitingWelcomeAdmission
        case blocked
        case prefixChanged(String)
    }

    /// Batches contiguous `.application` events in `scheduleDurableDrain` so large backlogs perform
    /// 2 Core Data transactions + 1 OpenMLS `saveState` per up to 32 messages (instead of 3 Core Data
    /// transactions + 1 OpenMLS `saveState` per message) while preserving the plaintext-before-ratchet
    /// crash-recovery invariant.
    private func drainApplicationBatchIfPossible(
        events: [E2eSyncEventEnvelope],
        startIndex: Int,
        accountId: String,
        cid: ChannelId,
        cidString: String
    ) -> (consumed: Int, outcome: DurableApplyOutcome)? {
        guard startIndex < events.count else { return nil }
        let effectiveCid = mlsGroupCid(for: cid)
        let firstDecryptableEpoch = firstDecryptableEpoch(for: effectiveCid)
        let welcomeBoundary: E2eSyncEventEnvelope?
        let joinBoundary: E2eSyncEventEnvelope?
        let awaitingBoundary: Bool
        do {
            welcomeBoundary = try installedGenerationWelcomeBoundary(for: cidString)
            joinBoundary = try welcomeBoundary ?? durableInboxStore.localJoinBoundary(
                accountId: accountId,
                scopeCid: cidString
            )
            awaitingBoundary = try durableInboxStore.localJoinReceiptProof(
                accountId: accountId,
                scopeCid: cidString
            )?.status == .merged && joinBoundary == nil && welcomeBoundary == nil
        } catch {
            return nil
        }
        let groupLoaded = mlsClient.isGroupLoaded(cid: effectiveCid.rawValue)

        // Fast Path A: contiguous non-cryptographic `.preJoinHistorical` / `.pendingGroup` run (up to 100).
        var nonCryptoBatch: [(E2eSyncEventEnvelope, E2eeApplicationDisposition)] = []
        var cursor = startIndex
        while cursor < events.count && nonCryptoBatch.count < 100 {
            let env = events[cursor]
            switch env.event {
            case .application(let data) where !data.isSystemMessage:
                let action = E2eeApplicationEpochAction.resolve(
                    envelope: env,
                    messageEpoch: data.mlsEpoch,
                    firstDecryptableEpoch: firstDecryptableEpoch,
                    joinBoundary: joinBoundary,
                    awaitingExternalCommitBoundary: awaitingBoundary,
                    hasGroup: groupLoaded
                )
                switch action {
                case .preJoinHistorical:
                    nonCryptoBatch.append((env, .preJoinHistorical))
                    cursor += 1
                case .pendingGroup:
                    nonCryptoBatch.append((env, .pendingGroup))
                    cursor += 1
                case .decrypt:
                    cursor = events.count // stop scanning non-crypto run
                }
            case .messageUpdated(let data) where data.message.encryptedData != nil && !groupLoaded:
                let targetCid = data.message.cid ?? data.cid ?? cid
                if targetCid == cid || (targetCid.type == .topic && mlsGroupCid(for: targetCid) == effectiveCid) {
                    nonCryptoBatch.append((env, .pendingGroup))
                    cursor += 1
                } else {
                    cursor = events.count
                }
            default:
                cursor = events.count
            }
        }
        if !nonCryptoBatch.isEmpty {
            do {
                try durableInboxStore.markApplicationDispositionsAndApplied(
                    accountId: accountId,
                    scopeCid: cidString,
                    applications: nonCryptoBatch
                )
                let preJoinIds: [MessageId] = nonCryptoBatch.compactMap { env, disposition in
                    guard disposition == .preJoinHistorical,
                          case .application(let data) = env.event else { return nil }
                    return data.id
                }
                if !preJoinIds.isEmpty {
                    markMessagesTerminallyUnavailable(preJoinIds)
                }
                return (nonCryptoBatch.count, .applied)
            } catch let E2eeDurableInboxError.outOfOrderApply(expected, actual) where expected != actual {
                return (nonCryptoBatch.count, .prefixChanged(expected))
            } catch {
                return nil
            }
        }

        // Fast Path B: contiguous decryptable `.application` run (up to 32 messages).
        guard groupLoaded else { return nil }
        struct Candidate {
            let envelope: E2eSyncEventEnvelope
            let data: E2eSyncApplicationData
            let targetCid: ChannelId
            let ciphertext: Data
        }
        var candidates: [Candidate] = []
        candidates.reserveCapacity(32)
        var scan = startIndex
        while scan < events.count && candidates.count < 32 {
            let env = events[scan]
            guard case .application(let data) = env.event,
                  !data.isSystemMessage,
                  let mlsCiphertext = data.mlsCiphertext else { break }
            let action = E2eeApplicationEpochAction.resolve(
                envelope: env,
                messageEpoch: data.mlsEpoch,
                firstDecryptableEpoch: firstDecryptableEpoch,
                joinBoundary: joinBoundary,
                awaitingExternalCommitBoundary: awaitingBoundary,
                hasGroup: true
            )
            guard case .decrypt = action else { break }
            let targetCid = data.cid.flatMap { try? ChannelId(cid: $0) } ?? cid
            let cipherData = Data(mlsCiphertext)
            if durableOwnPlaintext(messageId: data.id, ciphertext: cipherData, cid: targetCid) != nil {
                break
            }
            candidates.append(Candidate(envelope: env, data: data, targetCid: targetCid, ciphertext: cipherData))
            scan += 1
        }
        guard !candidates.isEmpty else { return nil }

        // Batch-check existing MessageDecryptDTOs in one read so any crash-replay cached message
        // runs through the exact single-event MessageAlreadyConsumed recovery path.
        let candidateIds = candidates.map(\.data.id)
        var existingDecryptIds = Set<String>()
        e2eReadContext.performAndWait {
            let req = NSFetchRequest<MessageDecryptDTO>(entityName: MessageDecryptDTO.entityName)
            req.predicate = NSPredicate(format: "messageId IN %@", candidateIds)
            if let rows = try? self.e2eReadContext.fetch(req) {
                existingDecryptIds = Set(rows.map(\.messageId))
            }
        }
        var uncachedCount = 0
        while uncachedCount < candidates.count && !existingDecryptIds.contains(candidates[uncachedCount].data.id) {
            uncachedCount += 1
        }
        guard uncachedCount > 0 else { return nil }
        let batchCandidates = Array(candidates.prefix(uncachedCount))

        let group: Group
        do {
            group = try mlsClient.loadGroup(with: effectiveCid.rawValue)
        } catch {
            return nil
        }

        struct DecryptedItem {
            let candidate: Candidate
            let payload: E2ePayload
            let ciphertextHash: Data
        }
        var decryptedItems: [DecryptedItem] = []
        decryptedItems.reserveCapacity(batchCandidates.count)
        var postDecryptValidationFailure: (Candidate, Error)? = nil

        for (idx, item) in batchCandidates.enumerated() {
            MlsIncomingTrace.record(.decryptStarted, uuid: item.data.id, ciphertext: item.ciphertext)
            let processed: MlsProcessedApplicationMessage
            do {
                processed = try mlsClient.processApplicationMessage(data: item.ciphertext, in: group)
            } catch {
                // OpenMLS does not advance the ratchet on decryption failure.
                if idx == 0 {
                    return nil // Let single-event path record exact failure/repair state.
                }
                break
            }
            MlsIncomingTrace.record(.decryptSucceeded, uuid: item.data.id, ciphertext: item.ciphertext)
            do {
                let validated = try validatedPayload(
                    processed.payload,
                    processedAAD: processed.aad,
                    messageId: item.data.id,
                    cid: item.targetCid,
                    expectedEnvelope: item.data.e2eeReceivedEnvelope
                )
                let hash = Data(SHA256.hash(data: item.ciphertext))
                decryptedItems.append(DecryptedItem(candidate: item, payload: validated, ciphertextHash: hash))
            } catch {
                // Ratchet already advanced for this message; persist healthy prefix + saveState first,
                // then record permanent repair issue and advance past this message cleanly.
                MlsIncomingTrace.record(.decryptFailed, uuid: item.data.id, ciphertext: item.ciphertext, error: error)
                postDecryptValidationFailure = (item, error)
                break
            }
        }

        guard !decryptedItems.isEmpty || postDecryptValidationFailure != nil else { return nil }

        do {
            // 1. Persist ALL decrypted plaintexts + mark plaintextPersisted=true in ONE Core Data transaction.
            //    Prefetch ALL MessageDTOs and MessageDecryptDTOs in 2 bulk `IN %@` fetch requests
            //    (eliminating 2N per-item fetches) and promote channel previews once per channel at the end.
            var supersededIds = Set<String>()
            if !decryptedItems.isEmpty {
                let eventIds = decryptedItems.map(\.candidate.envelope.eventId)
                let messageIds = Set(decryptedItems.map(\.candidate.data.id))
                try database.writeAndWait { session in
                    let context = session as? NSManagedObjectContext
                    var prefetchedMessages: [String: MessageDTO]?
                    var prefetchedDecrypts: [String: MessageDecryptDTO]?
                    if let context {
                        prefetchedMessages = try MessageDTO.load(ids: messageIds, context: context)
                        prefetchedDecrypts = try MessageDecryptDTO.load(messageIds: messageIds, context: context)
                    }
                    var newestPreviewByChannelCid: [String: MessageDTO] = [:]
                    for item in decryptedItems {
                        let messageId = item.candidate.data.id
                        let message = prefetchedMessages?[messageId] ?? (context == nil ? session.message(id: messageId) : nil)
                        if let incomingUpdatedAt = item.candidate.data.updatedAt,
                           let message,
                           message.deletedAt == nil, !message.isHardDeleted, message.type != "deleted",
                           let existingCipher = message.encryptedData,
                           existingCipher != item.candidate.ciphertext,
                           incomingUpdatedAt > message.updatedAt.bridgeDate {
                            // Bellboy `/v1/e2ee/scope_sync` returns the mutated-in-place `messages`-table
                            // row carrying the newer edited ciphertext (`updated_at > message.updatedAt`).
                            // Promote `MessageDTO.encryptedData` before `saveMessageDecrypt` so the
                            // edited plaintext is cached under `item.ciphertextHash` (preventing a
                            // `SecretReuseError` when the subsequent `message_updated` replays the
                            // identical edited ciphertext).
                            message.encryptedData = item.candidate.ciphertext
                            message.updatedAt = incomingUpdatedAt.bridgeDate
                        }
                        do {
                            let savedDecrypt: MessageDecryptDTO
                            if let context {
                                savedDecrypt = try context.saveMessageDecrypt(
                                    payload: item.payload,
                                    messageId: messageId,
                                    ciphertextHash: item.ciphertextHash,
                                    prefetchedMessages: prefetchedMessages,
                                    prefetchedDecrypts: prefetchedDecrypts,
                                    promotePreview: false
                                )
                                prefetchedDecrypts?[messageId] = savedDecrypt
                            } else {
                                savedDecrypt = try session.saveMessageDecrypt(
                                    payload: item.payload,
                                    messageId: messageId,
                                    ciphertextHash: item.ciphertextHash
                                )
                            }
                            if let message {
                                if message.encryptedData == nil {
                                    message.encryptedData = item.candidate.ciphertext
                                }
                                if message.decryptedMessage !== savedDecrypt {
                                    message.decryptedMessage = savedDecrypt
                                }
                                message.text = item.payload.text
                                message.e2eeTerminalStateRaw = E2eeMessageTerminalState.normal.rawValue
                                message.forwardCid = item.payload.authenticatedMetadata?.forwardCid
                                message.prepareDefaultSortKeyIfNeeded()
                                if let context,
                                   let channel = message.channel,
                                   MessageDTO.isEligibleChannelPreview(message, cid: channel.cid, context: context) {
                                    let existing = newestPreviewByChannelCid[channel.cid]
                                    let candidateDate = (message.locallyCreatedAt ?? message.createdAt).bridgeDate
                                    let existingDate = existing.map { ($0.locallyCreatedAt ?? $0.createdAt).bridgeDate } ?? .distantPast
                                    if candidateDate >= existingDate {
                                        newestPreviewByChannelCid[channel.cid] = message
                                    }
                                }
                            }
                        } catch E2eCachedAttachmentsError.staleCiphertext {
                            // MessageDTO already holds a newer edited ciphertext (e.g. from REST
                            // query) or was deleted. Preserve the newer MessageDTO without
                            // overwriting it, while still advancing the OpenMLS ratchet and durable
                            // inbox cursor so the subsequent `message_updated` / `message_deleted`
                            // event applies cleanly instead of blocking the entire scope.
                            supersededIds.insert(messageId)
                        }
                    }
                    if let context {
                        for (_, newestMessage) in newestPreviewByChannelCid {
                            context.promoteChannelPreviewIfNewer(newestMessage)
                        }
                        let req = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
                        req.predicate = NSPredicate(
                            format: "accountId == %@ AND scopeCid == %@ AND eventId IN %@",
                            accountId,
                            cidString,
                            eventIds
                        )
                        try context.fetch(req).forEach { $0.plaintextPersisted = true }
                    }
                }
            }

            // 2. Capture pre-batch receive checkpoint, then save OpenMLS group ratchet state ONCE for the entire batch.
            let checkpointCaptured = mlsClient.captureReceiveCheckpoint(cid: effectiveCid.rawValue, group: group)
            var mlsStateSaved = false
            do {
                try mlsClient.saveState(of: group)
                mlsStateSaved = true

                // 3. Mark mlsStatePersisted + applied + advance applyCursor ONCE for the entire batch.
                if !decryptedItems.isEmpty {
                    try durableInboxStore.markDecryptedApplicationsAndApplied(
                        accountId: accountId,
                        scopeCid: cidString,
                        applications: decryptedItems.map(\.candidate.envelope)
                    )
                }
                if checkpointCaptured {
                    mlsClient.commitReceiveCheckpoint(cid: effectiveCid.rawValue)
                }
                let latestEnvelope = decryptedItems.last?.candidate.envelope
                let lkgCursor = latestEnvelope.map {
                    MlsLkgCursorSnapshot(createdAt: $0.createdAtRaw, eventId: $0.eventId)
                }
                recordBatchDecryptForCoalescedLkg(
                    scopeCid: effectiveCid.rawValue,
                    group: group,
                    decryptedCount: decryptedItems.count,
                    cursor: lkgCursor
                )
            } catch {
                var rolledBack = false
                if checkpointCaptured && mlsStateSaved {
                    rolledBack = mlsClient.rollbackReceiveCheckpointIfSafe(
                        cid: effectiveCid.rawValue,
                        group: group
                    )
                }
                if !rolledBack && mlsStateSaved {
                    let lkgOutcome = mlsClient.recoverScopeFromLkgBackup(
                        cid: effectiveCid.rawValue,
                        expectedGroupId: group.groupId(),
                        reason: "batch_decrypt_failure"
                    )
                    rolledBack = lkgOutcome.restored
                }
                if mlsStateSaved {
                    log.warning(
                        "[E2eSync] stage=receive_checkpoint_rollback scope=\(cidString) rolled_back=\(rolledBack)",
                        subsystems: .mls
                    )
                }
                throw error
            }

            // 4. Hydrate attachment previews & record contiguous msg_seq.
            let presentation = database.persistentStoreCoordinator.encryptedMessageStates
            for item in decryptedItems {
                if !supersededIds.contains(item.candidate.data.id) {
                    let key = EncryptedMessageStateStore.Key(
                        cid: item.candidate.targetCid.rawValue,
                        id: item.candidate.data.id,
                        ciphertext: item.candidate.ciphertext
                    )
                    presentation.set(.encrypted, for: key)
                    e2eeAttachmentReceiveCoordinator.hydratePreviews(
                        payload: item.payload,
                        messageId: item.candidate.data.id,
                        cid: item.candidate.targetCid,
                        source: .scopeSync
                    )
                }
                consumeDeferredRealtimeMsgSeq(messageId: item.candidate.data.id)
                recordRealtimeContiguousMsgSeq(
                    item.candidate.data.canonicalMessageSequence,
                    cid: item.candidate.targetCid,
                    scope: effectiveCid
                )
            }

            var consumed = decryptedItems.count
            if let (failedCandidate, validationError) = postDecryptValidationFailure {
                let category = (validationError as? E2eeSyncApplyError)?.repairCategory ?? "apply_failed"
                try? durableInboxStore.recordRepairIssue(
                    accountId: accountId,
                    scopeCid: cidString,
                    eventId: failedCandidate.envelope.eventId,
                    category: category,
                    details: String(describing: validationError)
                )
                try durableInboxStore.markApplied(
                    accountId: accountId,
                    scopeCid: cidString,
                    envelope: failedCandidate.envelope,
                    preservingFailure: true
                )
                consumed += 1
            }
            return (consumed, .applied)
        } catch let E2eeDurableInboxError.outOfOrderApply(expected, actual) where expected != actual {
            return (max(1, decryptedItems.count), .prefixChanged(expected))
        } catch {
            if !decryptedItems.isEmpty {
                blockDurableScope(cidString, eventId: decryptedItems.last?.candidate.envelope.eventId, error: error)
                return (decryptedItems.count, .blocked)
            }
            return nil
        }
    }

    /// A changed prefix is retried locally; genuine protocol failure blocks that prefix.
    /// Metadata and application repairs keep
    /// the exact cursor moving after their repair row is durable; they never change send safety.
    private func applyDurableEvent(
        _ event: E2eSyncEventEnvelope,
        accountId: String,
        cid: ChannelId,
        cidString: String
    ) -> DurableApplyOutcome {
        do {
            let disposition = try processSingleE2eSyncEvent(
                event,
                accountId: accountId,
                cid: cid,
                cidString: cidString
            )
            switch disposition {
            case .awaitingWelcomeAdmission:
                return .awaitingWelcomeAdmission
            case .obsoleteWelcome:
                try durableInboxStore.discardUnappliedWelcomes(accountId: accountId, scopeCid: cidString,
                    through: event.createdAt, eventId: event.eventId)
            case .application(.decrypted):
                try durableInboxStore.markApplicationPersistenceCompleted(
                    accountId: accountId, scopeCid: cidString, eventId: event.eventId
                )
                try durableInboxStore.markApplicationDispositionAndApplied(
                    accountId: accountId, scopeCid: cidString, envelope: event, disposition: .decrypted
                )
                log.info("[MLS] application_checkpoint stage=scope_cursor_saved result=committed", subsystems: .mls)
            case .application(let applicationDisposition):
                try durableInboxStore.markApplicationDispositionAndApplied(
                    accountId: accountId, scopeCid: cidString, envelope: event, disposition: applicationDisposition
                )
                if applicationDisposition == .preJoinHistorical,
                   case .application(let application) = event.event {
                    markMessagesTerminallyUnavailable([application.id])
                }
            case .preJoinEncryptedUpdate(let generation):
                try durableInboxStore.markApplied(accountId: accountId, scopeCid: cidString,
                    envelope: event, preJoinEncryptedUpdateGeneration: generation)
                log.info("[MLS] application_checkpoint stage=scope_cursor_saved result=committed", subsystems: .mls)
            case .requiresCursorAdvance:
                try durableInboxStore.markApplied(accountId: accountId, scopeCid: cidString, envelope: event,
                    installedWelcomeDeviceId: mlsClient.currentDeviceId)
            case .cursorAdvancedAtomically:
                break
            case let .finalizeExternalJoin(commitHash, epoch, deviceId, requireReceipt):
                let trace = E2eeJoinTrace.Context(cid: cidString)
                trace.info(
                    stage: "external_commit_finalizing",
                    source: "scope_sync",
                    protocolType: MLSProtocolType.externalCommit.rawValue,
                    receipt: joinReceiptTraceStatus(for: cidString),
                    groupLoaded: mlsClient.isGroupLoaded(cid: cidString),
                    localEpoch: epoch
                )
                try durableInboxStore.finalizeExternalJoinCommit(
                    accountId: accountId,
                    scopeCid: cidString,
                    envelope: event,
                    commitHash: commitHash,
                    epoch: epoch,
                    deviceId: deviceId,
                    requireReceipt: requireReceipt
                )
                normalizeHistoricalApplications(cid: cid)
                if let loadedGroup = try? mlsClient.loadGroup(with: cidString) {
                    mlsClient.captureVerifiedLkgBackup(
                        cid: cidString,
                        group: loadedGroup,
                        cursor: MlsLkgCursorSnapshot(createdAt: event.createdAtRaw, eventId: event.eventId),
                        trigger: "external_join"
                    )
                    clearPendingLkgCoalescing(for: cidString)
                }
                retryPendingGroupApplications(in: cid)
                reDecryptPendingMessages(in: cid, trigger: "external_join_ready")
                trace.info(
                    stage: "external_commit_finalized",
                    source: "scope_sync",
                    protocolType: MLSProtocolType.externalCommit.rawValue,
                    result: "receipt_and_boundary_persisted",
                    receipt: joinReceiptTraceStatus(for: cidString),
                    groupLoaded: mlsClient.isGroupLoaded(cid: cidString),
                    localEpoch: epoch
                )
            }
            return .applied
        } catch {
            if case let E2eeDurableInboxError.outOfOrderApply(expected, actual) = error,
               expected != actual {
                return .prefixChanged(expected)
            }
            let category = (error as? E2eeSyncApplyError)?.repairCategory ?? "apply_failed"
            try? durableInboxStore.recordRepairIssue(
                accountId: accountId,
                scopeCid: cidString,
                eventId: event.eventId,
                category: isKnownNonCryptoMetadata(event) ? "metadata_\(category)" : category,
                details: String(describing: error)
            )
            if isNonBlockingEvent(event) {
                if trySameEpochLkgSelfRescue(
                    accountId: accountId,
                    cid: cid,
                    cidString: cidString,
                    event: event,
                    error: error
                ) {
                    return .blocked
                }
                let terminalApplicationFailure = isTerminalApplicationDecryptFailure(event, cidString: cidString, error: error)
                let terminalUpdateFailure = isTerminalEncryptedUpdateCryptoFailure(event, error: error)
                do {
                    try durableInboxStore.markApplied(
                        accountId: accountId,
                        scopeCid: cidString,
                        envelope: event,
                        preservingFailure: true,
                        allowUnrecoverableCryptoFailure: terminalUpdateFailure || terminalApplicationFailure
                    )
                    log.debug(
                        "[E2ESyncHealth] sync_health=\(terminalApplicationFailure ? "quarantined_terminal" : "repairing") category=\(category)",
                        subsystems: .mls
                    )
                    if terminalApplicationFailure, case .application(let application) = event.event {
                        markMessagesTerminallyUnavailable([application.id])
                        let targetCid = application.cid.flatMap { try? ChannelId(cid: $0) } ?? cid
                        if let cipher = application.mlsCiphertext {
                            let key = EncryptedMessageStateStore.Key(
                                cid: targetCid.rawValue,
                                id: application.id,
                                ciphertext: Data(cipher)
                            )
                            database.persistentStoreCoordinator.encryptedMessageStates.set(.unavailable, for: key)
                        }
                        log.warning(
                            "mls_telemetry event=terminal_quarantined scope=\(cidString) count=1 reason=past_epoch_or_consumed",
                            subsystems: .mls
                        )
                    } else if terminalUpdateFailure, case .messageUpdated(let update) = event.event {
                        markMessagesTerminallyUnavailable([update.message.id])
                    }
                    return .applied
                } catch {
                    self.blockDurableScope(cidString, eventId: event.eventId, error: error)
                    return .blocked
                }
            }
            blockDurableScope(cidString, eventId: event.eventId, error: error)
            return .blocked
        }
    }

    private func isKnownNonCryptoMetadata(_ event: E2eSyncEventEnvelope) -> Bool {
        switch event.event {
        case .reaction, .messageDeleted, .messageUpdated, .messagePin:
            return true
        case .unknown(let type, _):
            return ["reaction", "message_deleted", "message_updated", "message_pin"].contains(type)
        default:
            return false
        }
    }

    private func isNonBlockingEvent(_ event: E2eSyncEventEnvelope) -> Bool {
        if isKnownNonCryptoMetadata(event) { return true }
        if case .application(let application) = event.event { return !application.isSystemMessage }
        return false
    }

    private func isTerminalApplicationDecryptFailure(
        _ event: E2eSyncEventEnvelope,
        cidString: String,
        error: Error
    ) -> Bool {
        guard case .application(let application) = event.event,
              !application.isSystemMessage else { return false }
        let localEpoch = (try? mlsClient.loadGroup(with: cidString).epoch()).map(Int64.init)
        return E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(
            error,
            localEpoch: localEpoch,
            incomingEpoch: application.mlsEpoch
        )
    }

    /// Layer 4 Defense: When a same-epoch application fails with structured
    /// `MlsError.TooDistantInThePast` and an outbound-fence-safe rolling LKG backup exists at
    /// an earlier state/cursor, automatically roll back to LKG, rewind the durable inbox cursor,
    /// and replay sequentially instead of permanently quarantining the message.
    private func trySameEpochLkgSelfRescue(
        accountId: String,
        cid: ChannelId,
        cidString: String,
        event: E2eSyncEventEnvelope,
        error: Error
    ) -> Bool {
        guard case .application(let application) = event.event,
              !application.isSystemMessage,
              case MlsError.TooDistantInThePast = error,
              let incomingEpoch = application.mlsEpoch,
              incomingEpoch >= 0,
              let localEpoch = (try? mlsClient.loadGroup(with: cidString).epoch()).map(Int64.init),
              localEpoch == incomingEpoch else {
            return false
        }
        syncLock.lock()
        let alreadyAttempted = sameEpochLkgRescuedEpochByScope[cidString] == incomingEpoch
        if !alreadyAttempted {
            sameEpochLkgRescuedEpochByScope[cidString] = incomingEpoch
        }
        syncLock.unlock()
        guard !alreadyAttempted else { return false }

        let outcome = mlsClient.recoverScopeFromLkgBackup(
            cid: cidString,
            reason: "same_epoch_too_distant_in_the_past"
        )
        guard outcome.restored else { return false }
        if let lkgCursor = outcome.cursor {
            try? durableInboxStore.rewindAfterLkgRestore(
                accountId: accountId,
                scopeCid: cidString,
                cursor: lkgCursor
            )
        }
        realtimeGapGate.lockScope(cidString)
        markRealtimeScopeDeferred(cidString, gap: true)
        log.warning(
            "mls_telemetry event=same_epoch_lkg_rescue_restored scope=\(cidString) epoch=\(incomingEpoch)",
            subsystems: .mls
        )
        performE2eChannelSync(cid: cid, telemetryTrigger: .channelGap)
        scheduleDurableDrain(cid: cid, cidString: cidString, resetProtocolBlock: true)
        return true
    }

    private func isTerminalEncryptedUpdateCryptoFailure(
        _ event: E2eSyncEventEnvelope,
        error: Error
    ) -> Bool {
        guard case .messageUpdated(let update) = event.event,
              update.message.encryptedData != nil else { return false }
        switch error {
        case MlsError.InvalidMessage,
             MlsError.CryptoError,
             MlsError.MessageAlreadyConsumed,
             MlsError.DeserializationError,
             MlsError.SerializationError:
            return true
        default:
            return false
        }
    }

    private func blockDurableScope(_ cidString: String, eventId: String?, error: Error) {
        if let eventId { MlsIncomingTrace.record(.scopeBlocked, uuid: eventId, ciphertext: nil, error: error) }
        durableApplyLock.lock()
        blockedDurableScopes.insert(cidString)
        durableApplyLock.unlock()
        log.error(
            "[E2ESyncHealth] sync_health=protocol_blocked has_event=\(eventId != nil) "
                + PrivacySafeLogMetadata.errorFields(error),
            subsystems: .mls
        )
    }

    private func isPreJoinHistorical(
        _ envelope: E2eSyncEventEnvelope,
        firstDecryptableEpoch: Int64
    ) -> Bool {
        guard case .application(let application) = envelope.event,
              !application.isSystemMessage,
              let messageEpoch = application.mlsEpoch else { return false }
        return messageEpoch < firstDecryptableEpoch
    }

    private func enqueuePreJoinHistoricalRun(
        _ events: [E2eSyncEventEnvelope],
        accountId: String,
        cidString: String
    ) {
        var claimedEvents: [E2eSyncEventEnvelope] = []
        var eventKeys: [String] = []
        durableApplyLock.lock()
        for event in events {
            let eventKey = "\(accountId)|\(cidString)|\(event.eventId)"
            if enqueuedDurableEvents.insert(eventKey).inserted {
                claimedEvents.append(event)
                eventKeys.append(eventKey)
            }
        }
        durableApplyLock.unlock()
        guard !claimedEvents.isEmpty else { return }

        let op = BlockOperation { [weak self] in
            guard let self else { return }
            defer {
                self.durableApplyLock.lock()
                eventKeys.forEach { self.enqueuedDurableEvents.remove($0) }
                self.durableApplyLock.unlock()
            }
            self.durableApplyLock.lock()
            let isBlocked = self.blockedDurableScopes.contains(cidString)
            self.durableApplyLock.unlock()
            guard !isBlocked else { return }

            do {
                try self.durableInboxStore.markApplicationDispositionsAndApplied(
                    accountId: accountId,
                    scopeCid: cidString,
                    applications: claimedEvents.map { ($0, .preJoinHistorical) }
                )
                let preJoinIds: [MessageId] = claimedEvents.compactMap { env in
                    guard case .application(let data) = env.event else { return nil }
                    return data.id
                }
                if !preJoinIds.isEmpty {
                    self.markMessagesTerminallyUnavailable(preJoinIds)
                }
            } catch {
                try? self.durableInboxStore.recordRepairIssue(
                    accountId: accountId,
                    scopeCid: cidString,
                    eventId: claimedEvents.first?.eventId,
                    category: "historical_batch_apply_failed",
                    details: String(describing: error)
                )
                self.durableApplyLock.lock()
                self.blockedDurableScopes.insert(cidString)
                self.durableApplyLock.unlock()
                log.error(
                    "[E2eSync] state=historical_batch_persist_failed action=scope_blocked "
                        + PrivacySafeLogMetadata.errorFields(error),
                    subsystems: .mls
                )
            }
        }
        op.queuePriority = .low
        enqueueGroupOperation(op, cidString: cidString)
    }

    private func enqueueE2eSyncEventsIndividually(
        _ events: [E2eSyncEventEnvelope],
        cid: ChannelId,
        cidString: String
    ) {
        guard let accountId = mlsClient.userId else {
            log.error("[E2eSync] Cannot enqueue durable events without an active account", subsystems: .mls)
            return
        }
        for event in events {
            let eventKey = "\(accountId)|\(cidString)|\(event.eventId)"
            durableApplyLock.lock()
            let isNewlyEnqueued = enqueuedDurableEvents.insert(eventKey).inserted
            durableApplyLock.unlock()
            guard isNewlyEnqueued else { continue }

            let op = BlockOperation { [weak self] in
                guard let self else { return }
                defer {
                    self.durableApplyLock.lock()
                    self.enqueuedDurableEvents.remove(eventKey)
                    self.durableApplyLock.unlock()
                }

                self.durableApplyLock.lock()
                let isBlocked = self.blockedDurableScopes.contains(cidString)
                self.durableApplyLock.unlock()
                guard !isBlocked else { return }

                do {
                    let disposition = try self.processSingleE2eSyncEvent(
                        event,
                        accountId: accountId,
                        cid: cid,
                        cidString: cidString
                    )
                    if case .application(.decrypted) = disposition {
                        try self.durableInboxStore.markApplicationPersistenceCompleted(
                            accountId: accountId,
                            scopeCid: cidString,
                            eventId: event.eventId
                        )
                    }
                    if case .application(let applicationDisposition) = disposition {
                        // Historical recovery is scheduled only for an explicitly queried page.
                        try self.durableInboxStore.markApplicationDispositionAndApplied(
                            accountId: accountId,
                            scopeCid: cidString,
                            envelope: event,
                            disposition: applicationDisposition
                        )
                        if applicationDisposition == .preJoinHistorical,
                           case .application(let application) = event.event {
                            self.markMessagesTerminallyUnavailable([application.id])
                        }
                    } else if case .preJoinEncryptedUpdate(let generation) = disposition {
                        try self.durableInboxStore.markApplied(accountId: accountId, scopeCid: cidString,
                            envelope: event, preJoinEncryptedUpdateGeneration: generation)
                    } else if case .obsoleteWelcome = disposition {
                        try self.durableInboxStore.discardUnappliedWelcomes(accountId: accountId, scopeCid: cidString,
                            through: event.createdAt, eventId: event.eventId)
                    } else if case .requiresCursorAdvance = disposition {
                        try self.durableInboxStore.markApplied(
                            accountId: accountId,
                            scopeCid: cidString,
                            envelope: event,
                            installedWelcomeDeviceId: self.mlsClient.currentDeviceId
                        )
                        if case .protocol(let protocolData) = event.event,
                           protocolData.type == .externalCommit,
                           let commit = protocolData.commit,
                           let deviceId = protocolData.deviceId {
                            try self.durableInboxStore.finalizeLocalJoinReceipt(
                                accountId: accountId,
                                scopeCid: cidString,
                                commitHash: Data(SHA256.hash(data: Data(commit))),
                                epoch: UInt64(protocolData.epoch),
                                deviceId: deviceId
                            )
                        }
                    }
                } catch {
                    let category = (error as? E2eeSyncApplyError)?.repairCategory ?? "apply_failed"
                    do {
                        try self.durableInboxStore.recordRepairIssue(
                            accountId: accountId,
                            scopeCid: cidString,
                            eventId: event.eventId,
                            category: category,
                            details: String(describing: error)
                        )
                    } catch {
                        log.error(
                            "[E2eSync] state=repair_issue_persist_failed "
                                + PrivacySafeLogMetadata.errorFields(error),
                            subsystems: .mls
                        )
                        // Without a durable repair record, advancing even an application event
                        // would erase the only actionable failure state. Keep the scope blocked
                        // and leave the exact raw inbox event unapplied for the next replay.
                        self.durableApplyLock.lock()
                        self.blockedDurableScopes.insert(cidString)
                        self.durableApplyLock.unlock()
                        log.error(
                            "[E2eSync] state=apply_blocked reason=repair_persistence_failed",
                            subsystems: .mls
                        )
                        return
                    }

                    // An application ciphertext is already durable in the inbox. Bellboy's
                    // recovery contract allows its cursor to advance after recording a repair
                    // issue, so one unreadable historical message cannot prevent later commits
                    // from advancing the group or block every new outgoing send. The raw event
                    // remains available by event ID for manual/PIN recovery and the UI keeps its
                    // encrypted placeholder. Protocol failures remain scope-blocking because
                    // skipping a commit would make every following epoch unsafe.
                    if case .application(let application) = event.event,
                       !application.isSystemMessage {
                        do {
                            try self.durableInboxStore.markApplied(
                                accountId: accountId,
                                scopeCid: cidString,
                                envelope: event,
                                preservingFailure: true
                            )
                            // Retain the placeholder; a queried page owns archive demand.
                            log.error(
                                "[E2eSync] state=application_repair_persisted action=continue "
                                    + PrivacySafeLogMetadata.errorFields(error),
                                subsystems: .mls
                            )
                            return
                        } catch {
                            log.error(
                                "[E2eSync] state=repaired_application_advance_failed "
                                    + PrivacySafeLogMetadata.errorFields(error),
                                subsystems: .mls
                            )
                        }
                    }

                    self.durableApplyLock.lock()
                    self.blockedDurableScopes.insert(cidString)
                    self.durableApplyLock.unlock()
                    log.error(
                        "[E2eSync] state=apply_blocked has_event=true "
                            + PrivacySafeLogMetadata.errorFields(error),
                        subsystems: .mls
                    )
                }
            }
            op.queuePriority = .low
            enqueueGroupOperation(op, cidString: cidString)
        }
    }

    /// Replays locally durable, unapplied events before newly fetched pages are enqueued.
    /// Starting a new sync run clears the in-memory block so the first failed event can retry;
    /// if the root cause is still present it immediately records the failure and blocks again.
    private func replayDurablePendingEvents(scopeCids: Set<String>) {
        for cidString in scopeCids {
            guard let cid = try? ChannelId(cid: cidString) else { continue }
            scheduleDurableDrain(cid: cid, cidString: cidString, resetProtocolBlock: true)
        }
    }

    /// Applies a single E2EE sync event. Must run on `MlsMutationExecutor`.
    private func processSingleE2eSyncEvent(
        _ envelope: E2eSyncEventEnvelope,
        accountId: String,
        cid: ChannelId,
        cidString: String
    ) throws -> E2eeSyncApplyDisposition {
        switch envelope.event {
        case .protocol(let data):
            readinessLock.lock(); dormantBootstrapScopes.remove(cidString); readinessLock.unlock()
            return try applyE2eSyncProtocolEvent(
                data,
                accountId: accountId,
                eventId: envelope.eventId,
                envelope: envelope,
                cidString: cidString
            )
        case .application(let data):
            if !data.isSystemMessage { readinessLock.lock(); dormantBootstrapScopes.remove(cidString); readinessLock.unlock() }
            if data.isSystemMessage {
                handleSystemMessage(data, cid: cid)
                let targetCid = data.cid.flatMap { try? ChannelId(cid: $0) } ?? cid
                recordRealtimeContiguousMsgSeq(data.canonicalMessageSequence, cid: targetCid, scope: mlsGroupCid(for: cid))
            } else {
                let effectiveCid = mlsGroupCid(for: cid)
                let localGeneration = Int(
                    mlsClient.loadGenerationMarker(cid: effectiveCid.rawValue)?.generation ?? 0
                )
                if data.groupGeneration < localGeneration {
                    guard let cipher = data.mlsCiphertext else { throw E2eeSyncApplyError.missingCiphertext(messageId: data.id) }
                    do {
                        _ = try retainedHistoricalPayload(messageId: data.id, encryptedData: Data(cipher), cid: cid,
                            generation: data.groupGeneration, expectedEnvelope: data.e2eeReceivedEnvelope)
                        return .application(.decrypted)
                    } catch {
                        // Missing historical secrets cannot authorize current-provider decrypt
                        // or block eligible current-generation work in this scope.
                        return .application(.preJoinHistorical)
                    }
                }
                if data.groupGeneration > localGeneration {
                    enqueueBootstrap(for: effectiveCid)
                    return .application(.pendingGroup)
                }
                let firstDecryptableEpoch = firstDecryptableEpoch(for: effectiveCid)
                let welcomeBoundary = try installedGenerationWelcomeBoundary(for: cidString)
                let joinBoundary = try welcomeBoundary ?? durableInboxStore.localJoinBoundary(
                    accountId: accountId,
                    scopeCid: cidString
                )
                let awaitingBoundary = try durableInboxStore.localJoinReceiptProof(
                    accountId: accountId,
                    scopeCid: cidString
                )?.status == .merged && joinBoundary == nil && welcomeBoundary == nil
                let groupLoaded = mlsClient.isGroupLoaded(cid: effectiveCid.rawValue)
                let action = E2eeApplicationEpochAction.resolve(
                    envelope: envelope,
                    messageEpoch: data.mlsEpoch,
                    firstDecryptableEpoch: firstDecryptableEpoch,
                    joinBoundary: joinBoundary,
                    awaitingExternalCommitBoundary: awaitingBoundary,
                    hasGroup: groupLoaded
                )
                let actionName: String
                switch action {
                case .preJoinHistorical: actionName = "pre_join_historical"
                case .pendingGroup: actionName = "pending_group"
                case .decrypt: actionName = "decrypt"
                }
                E2eeJoinTrace.Context(cid: cidString).info(
                    stage: "application_epoch_classified",
                    source: "scope_sync",
                    result: actionName,
                    receipt: joinReceiptTraceStatus(for: cidString),
                    groupLoaded: groupLoaded,
                    eventEpoch: data.mlsEpoch.map(Int.init),
                    firstDecryptableEpoch: firstDecryptableEpoch
                )
                switch action {
                case .preJoinHistorical:
                    return .application(.preJoinHistorical)
                case .pendingGroup:
                    return .application(.pendingGroup)
                case .decrypt:
                    break
                }
                // Call the synchronous body directly — we are already on the mutation executor,
                // so we must NOT re-enqueue via decryptMessagePayload (that would deadlock
                // the serial queue waiting on itself).
                guard let mlsCiphertext = data.mlsCiphertext else {
                    throw E2eeSyncApplyError.missingCiphertext(messageId: data.id)
                }
                let targetCid = data.cid.flatMap { try? ChannelId(cid: $0) } ?? cid
                if let cached = durableOwnPlaintext(
                    messageId: data.id,
                    ciphertext: Data(mlsCiphertext),
                    cid: targetCid
                ) {
                    e2eeAttachmentReceiveCoordinator.hydratePreviews(
                        payload: cached,
                        messageId: data.id,
                        cid: targetCid,
                        source: .scopeSync
                    )
                    consumeDeferredRealtimeMsgSeq(messageId: data.id)
                    recordRealtimeContiguousMsgSeq(data.canonicalMessageSequence, cid: targetCid, scope: effectiveCid)
                    return .application(.decrypted)
                }
                _ = try decryptMessagePayloadSyncThrowing(
                    messageId: data.id,
                    encryptedData: Data(mlsCiphertext),
                    cid: targetCid,
                    receiveSource: .scopeSync,
                    expectedEnvelope: data.e2eeReceivedEnvelope,
                    incomingUpdatedAt: data.updatedAt
                )
                consumeDeferredRealtimeMsgSeq(messageId: data.id)
                recordRealtimeContiguousMsgSeq(data.canonicalMessageSequence, cid: targetCid, scope: effectiveCid)
                return .application(.decrypted)
            }
        case .reaction(let data):
            try handleReactionSyncEvent(data)
        case .messageDeleted(let data):
            try handleMessageDeletedSyncEvent(data)
        case .messageUpdated(let data):
            let effectiveCid = mlsGroupCid(for: cid)
            let targetCid = data.message.cid ?? data.cid ?? cid
            guard targetCid == cid || (targetCid.type == .topic && mlsGroupCid(for: targetCid) == effectiveCid) else {
                throw E2eeArchiveError.invalidData
            }
            if data.message.encryptedData != nil, !mlsClient.isGroupLoaded(cid: effectiveCid.rawValue) {
                return .application(.pendingGroup)
            }
            let generation = Int(mlsClient.loadGenerationMarker(cid: effectiveCid.rawValue)?.generation ?? 0)
            if try durableInboxStore.isPreJoinEncryptedUpdate(accountId: accountId, scopeCid: cidString,
                envelope: envelope, generation: generation) {
                return .preJoinEncryptedUpdate(generation: generation)
            }
            try applyMessageUpdatedSyncEvent(data, cid: targetCid)
        case .messagePin(let data):
            let effectiveCid = mlsGroupCid(for: cid)
            let targetCid = data.message.cid ?? cid
            guard targetCid == cid || (targetCid.type == .topic && mlsGroupCid(for: targetCid) == effectiveCid) else {
                throw E2eeArchiveError.invalidData
            }
            try handleMessagePinSyncEvent(data, cid: targetCid)
        case .memberRemoved(let data, let createdAt):
            log.info(
                "mls_membership_trace stage=removed event_id=\(envelope.eventId) created_at_ms=\(Int64(createdAt.timeIntervalSince1970 * 1000)) "
                    + "self_remove=\(data.selfRemove) target_user=\(data.memberContainer.member?.userId ?? "none")",
                subsystems: .mls
            )
            log.info(
                "[MLS] state=membership_event_received source=scope_sync event_id=\(envelope.eventId) "
                    + "created_at=\(createdAt.timeIntervalSince1970) self_remove=\(data.selfRemove) "
                    + "target_user=\(data.memberContainer.member?.userId ?? "missing")",
                subsystems: .mls
            )
            try handleMemberRemovedSyncEvent(data, cid: cid, removedAt: createdAt)
        case .inviteAccepted(let data, _):
            handleInviteRespondSyncEvent(data, cid: cid, accepted: true)
        case .inviteRejected(let data, let rejectedAt):
            if (data.mlsEnabled || mlsClient.isGroupLoaded(cid: cid.rawValue)),
               let userId = data.memberContainer.member?.userId {
                try handleInviteRejection(cid: cid, userId: userId, rejectedAt: rejectedAt)
            }
        case .inviteMessagingRejected(let data, _):
            handleInviteRespondSyncEvent(data, cid: cid)
        case .inviteMessagingSkipped(let data, _):
            handleInviteRespondSyncEvent(data, cid: cid)
        case .websocketEvent(let payload):
            try handleWebsocketEvent(payload)
        case .unknown(let type, _):
            throw E2eeSyncApplyError.unsupportedEvent(type: type)
        }
        return .requiresCursorAdvance
    }

    private func firstDecryptableEpoch(for cid: ChannelId) -> Int64? {
        var epoch: Int64?
        // Receipt/drain work can hold the serialized MLS executor while a main
        // callback waits for that executor. Read committed metadata off the UI queue.
        e2eReadContext.performAndWait {
            epoch = ChannelDTO.load(cid: cid, context: e2eReadContext)?
                .mlsFirstDecryptableEpoch?.int64Value
        }
        return epoch
    }

    private func normalizeHistoricalApplicationsAndWait(cid: ChannelId) throws {
        guard let accountId = mlsClient.userId,
              let firstEpoch = firstDecryptableEpoch(for: mlsGroupCid(for: cid)) else { return }
        let boundary = try durableInboxStore.localJoinBoundary(
            accountId: accountId,
            scopeCid: cid.rawValue
        )
        try durableInboxStore.normalizePreJoinHistoricalApplications(
            accountId: accountId,
            scopeCid: cid.rawValue,
            firstDecryptableEpoch: firstEpoch,
            joinBoundary: boundary
        )
        let preJoinEvents = (try? durableInboxStore.loadApplicationEvents(
            accountId: accountId,
            scopeCid: cid.rawValue,
            disposition: .preJoinHistorical
        )) ?? []
        let preJoinIds: [MessageId] = preJoinEvents.compactMap { envelope in
            guard case .application(let data) = envelope.event else { return nil }
            return data.id
        }
        if !preJoinIds.isEmpty {
            markMessagesTerminallyUnavailable(preJoinIds)
        }
    }

    private func normalizeHistoricalApplications(cid: ChannelId) {
        do {
            try normalizeHistoricalApplicationsAndWait(cid: cid)
        } catch {
            log.error(
                "[E2eSync] state=historical_application_normalize_failed",
                subsystems: .mls
            )
        }
    }

    func durableOwnPlaintext(
        messageId: MessageId,
        ciphertext: Data,
        cid: ChannelId
    ) -> E2ePayload? {
        let scopeRaw = mlsGroupCid(for: cid).rawValue
        let ciphertextHash = Data(SHA256.hash(data: ciphertext))
        var payload: E2ePayload?
        var needsEncryptedDataBackfill = false
        e2eReadContext.performAndWait {
            var message = self.fetchStoredMessageRow(id: messageId, in: self.e2eReadContext)
            if message == nil || message?.decryptedMessage == nil {
                self.e2eReadContext.refreshAllObjects()
                message = self.fetchStoredMessageRow(id: messageId, in: self.e2eReadContext)
            }
            guard let message else { return }
            let messageCid = message.cid ?? message.channel?.cid
            let matchesScope = messageCid == cid.rawValue
                || messageCid == scopeRaw
                || message.channel?.mlsGroupCid == scopeRaw
            guard matchesScope,
                  let decrypted = message.decryptedMessage else { return }
            if message.encryptedData == ciphertext {
                payload = try? decrypted.asPayload()
            } else if message.encryptedData == nil,
                      decrypted.ciphertextHash == ciphertextHash,
                      let decoded = try? decrypted.asPayload() {
                payload = decoded
                needsEncryptedDataBackfill = true
            }
        }
        if needsEncryptedDataBackfill {
            try? database.writeAndWait { session in
                if let message = session.message(id: messageId), message.encryptedData == nil {
                    message.encryptedData = ciphertext
                }
            }
        }
        return payload
    }

    private func hydrateDurablePayloadIfPresent(
        messageId: MessageId,
        cid: ChannelId,
        source: E2eeAttachmentReceiveSource
    ) {
        var payload: E2ePayload?
        e2eReadContext.performAndWait {
            payload = MessageDecryptDTO.load(messageId: messageId, context: e2eReadContext)
                .flatMap { try? $0.asPayload() }
        }
        guard let payload else { return }
        e2eeAttachmentReceiveCoordinator.hydratePreviews(
            payload: payload,
            messageId: messageId,
            cid: cid,
            source: source
        )
    }

    /// Restores process-local E2EE preview bytes for messages materialized by a channel query.
    ///
    /// Decrypted preview bytes intentionally live only in `E2eeAttachmentPreviewCache`, so they
    /// disappear after every relaunch. A scope sync with no new application events cannot restore
    /// that cache by itself. Channel queries, however, materialize the visible message page on
    /// every open/reload; use that boundary to rehydrate only the previews in that page from the
    /// durable authenticated manifests. Original assets remain explicit user-initiated downloads.
    func hydrateCachedAttachmentPreviews(messageIds: [MessageId], cid: ChannelId) {
        guard !messageIds.isEmpty else { return }
        let uniqueMessageIds = Array(Set(messageIds))
        let assertOwner = captureRetainedHistoryOwner()
        let operation = BlockOperation { [weak self] in
            guard let self, (try? assertOwner()) != nil else { return }
            let current = self.groupGeneration(for: cid)
            var retained: [(String, Data, Int)] = []
            self.e2eReadContext.performAndWait {
                for id in uniqueMessageIds.prefix(100) {
                    guard let row = self.e2eReadContext.message(id: id), let bytes = row.encryptedData,
                          row.decryptedMessage == nil, row.mlsGroupGeneration < current else { continue }
                    retained.append((id, bytes, Int(row.mlsGroupGeneration)))
                }
            }
            for (id, bytes, generation) in retained {
                guard (try? assertOwner()) != nil else { return }
                _ = try? self.retainedHistoricalPayload(messageId: id, encryptedData: bytes, cid: cid, generation: generation)
            }
        }
        operation.queuePriority = .high
        enqueueGroupOperation(operation, cidString: mlsGroupCid(for: cid).rawValue)
        e2eReadContext.perform { [weak self] in
            guard let self else { return }
            for messageId in uniqueMessageIds {
                guard let payload = MessageDecryptDTO.load(messageId: messageId, context: self.e2eReadContext)
                    .flatMap({ try? $0.asPayload() }),
                    !payload.e2eeAttachments.isEmpty else { continue }
                self.e2eeAttachmentReceiveCoordinator.hydratePreviews(
                    payload: payload,
                    messageId: messageId,
                    cid: cid,
                    source: .cachedModel
                )
            }
        }
    }

    /// Loads the authenticated preview for one Channel Info projection item.
    ///
    /// The public item intentionally does not expose its manifest or key material. Resolve those
    /// bytes again from the durable decrypted-message cache, then join the same bounded preview
    /// flight used by websocket/scope-sync hydration. A manifest without a preview is a valid
    /// original-only attachment and returns `nil`; it must never trigger an original download.
    func loadChannelInfoAttachmentPreview(
        for item: E2eeChannelAttachmentListItem
    ) async throws -> Data? {
#if canImport(UIKit)
        let protectedDataAvailable = await MainActor.run {
            UIApplication.shared.isProtectedDataAvailable
        }
        try E2eeChannelAttachmentPreviewAccessGate.requireProtectedData(
            isAvailable: protectedDataAvailable
        )
#endif
        let messageId = item.messageId
        let attachmentId = item.attachmentId
        let cid = item.cid
        let manifest: E2eeAttachmentManifestV1 = try await withCheckedThrowingContinuation { continuation in
            e2eReadContext.perform { [e2eReadContext] in
                do {
                    guard let payload = try MessageDecryptDTO.load(
                        messageId: messageId,
                        context: e2eReadContext
                    ).flatMap({ try $0.asPayload() }),
                    let manifest = payload.e2eeAttachments.first(where: {
                        $0.attachmentId == attachmentId
                    }) else {
                        throw E2eeChannelAttachmentProjectionError.missingManifest
                    }
                    try manifest.validate()
                    continuation.resume(returning: manifest)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        try Task.checkCancellation()
        return try await e2eeAttachmentReceiveCoordinator.loadPreview(
            manifest: manifest,
            cid: cid,
            source: .channelInfo
        )
    }

    /// On-demand preview hydration triggered when a visible timeline tile misses the in-memory
    /// E2EE preview cache (e.g. after memory warning, scroll back, or cold relaunch).
    func requestTimelinePreviewHydration(attachmentId: AttachmentId, opaqueURL: URL) {
        guard let targetAttachmentId = E2eeAttachmentPreviewCache.opaqueAttachmentId(from: opaqueURL) else {
            return
        }
        let messageId = attachmentId.messageId
        let cid = attachmentId.cid
        let fallbackIndex = attachmentId.index
        e2eReadContext.perform { [weak self, e2eReadContext] in
            guard let self else { return }
            guard let payload = try? MessageDecryptDTO.load(
                messageId: messageId,
                context: e2eReadContext
            ).flatMap({ try $0.asPayload() }),
            let resolvedIndex = payload.e2eeAttachments.firstIndex(where: { $0.attachmentId == targetAttachmentId })
                ?? (payload.e2eeAttachments.indices.contains(fallbackIndex) ? fallbackIndex : nil) else {
                E2eeAttachmentPreviewCache.shared.notifyPreviewFailed(
                    assetId: nil,
                    attachmentId: targetAttachmentId
                )
                return
            }
            let manifest = payload.e2eeAttachments[resolvedIndex]
            self.e2eeAttachmentReceiveCoordinator.hydrateTimelinePreview(
                manifest: manifest,
                index: resolvedIndex,
                messageId: messageId,
                cid: cid,
                source: .cachedModel
            )
        }
    }

    private func retryPendingGroupApplications(in cid: ChannelId) {
        guard let accountId = mlsClient.userId else { return }
        let scopeCid = cid.rawValue
        let op = BlockOperation { [weak self] in
            guard let self else { return }
            do {
                let events = try self.durableInboxStore.loadApplicationEvents(
                    accountId: accountId,
                    scopeCid: scopeCid,
                    disposition: .pendingGroup
                )
                let firstEpoch = self.firstDecryptableEpoch(for: self.mlsGroupCid(for: cid))
                let welcomeBoundary = try self.installedGenerationWelcomeBoundary(for: scopeCid)
                let boundary = try welcomeBoundary ?? self.durableInboxStore.localJoinBoundary(
                    accountId: accountId,
                    scopeCid: scopeCid
                )
                let awaitingBoundary = try self.durableInboxStore.localJoinReceiptProof(
                    accountId: accountId,
                    scopeCid: scopeCid
                )?.status == .merged && boundary == nil && welcomeBoundary == nil
                for envelope in events {
                    do {
                        guard case .application(let application) = envelope.event else { continue }
                        let action = E2eeApplicationEpochAction.resolve(
                            envelope: envelope,
                            messageEpoch: application.mlsEpoch,
                            firstDecryptableEpoch: firstEpoch,
                            joinBoundary: boundary,
                            awaitingExternalCommitBoundary: awaitingBoundary,
                            hasGroup: self.mlsClient.isGroupLoaded(cid: self.mlsGroupCid(for: cid).rawValue)
                        )
                        if action == .preJoinHistorical {
                            try self.durableInboxStore.updateAppliedApplicationDisposition(
                                accountId: accountId,
                                scopeCid: scopeCid,
                                eventId: envelope.eventId,
                                disposition: .preJoinHistorical
                            )
                            self.markMessagesTerminallyUnavailable([application.id])
                            continue
                        }
                        guard action == .decrypt else { continue }
                        guard let ciphertext = application.mlsCiphertext else { continue }
                        if let cached = self.durableOwnPlaintext(
                            messageId: application.id,
                            ciphertext: Data(ciphertext),
                            cid: cid
                        ) {
                            self.e2eeAttachmentReceiveCoordinator.hydratePreviews(
                                payload: cached,
                                messageId: application.id,
                                cid: cid,
                                source: .scopeSync
                            )
                            try self.durableInboxStore.markApplicationPersistenceCompleted(
                                accountId: accountId,
                                scopeCid: scopeCid,
                                eventId: envelope.eventId
                            )
                            try self.durableInboxStore.updateAppliedApplicationDisposition(
                                accountId: accountId,
                                scopeCid: scopeCid,
                                eventId: envelope.eventId,
                                disposition: .decrypted
                            )
                            continue
                        }
                        _ = try self.decryptMessagePayloadSyncThrowing(
                            messageId: application.id,
                            encryptedData: Data(ciphertext),
                            cid: cid,
                            receiveSource: .scopeSync,
                            expectedEnvelope: application.e2eeReceivedEnvelope
                        )
                        try self.durableInboxStore.markApplicationPersistenceCompleted(
                            accountId: accountId,
                            scopeCid: scopeCid,
                            eventId: envelope.eventId
                        )
                        try self.durableInboxStore.updateAppliedApplicationDisposition(
                            accountId: accountId,
                            scopeCid: scopeCid,
                            eventId: envelope.eventId,
                            disposition: .decrypted
                        )
                    } catch {
                        try? self.durableInboxStore.recordRepairIssue(
                            accountId: accountId,
                            scopeCid: scopeCid,
                            eventId: envelope.eventId,
                            category: "application_decrypt_failed",
                            details: String(describing: error)
                        )
                    }
                }
            } catch {
                log.error(
                    "[E2eSync] state=pending_group_retry_failed "
                        + PrivacySafeLogMetadata.errorFields(error),
                    subsystems: .mls
                )
            }
        }
        let scopeRaw = mlsGroupCid(for: cid).rawValue
        readinessLock.lock()
        let isForegroundDrain = activeBootstrapCid == scopeRaw
        readinessLock.unlock()
        op.queuePriority = isForegroundDrain ? .high : .low
        enqueueGroupOperation(op, cidString: scopeRaw)
    }

    /// Handles a websocket event received during E2EE sync by dispatching it
    /// through the standard event processing pipeline.
    private func handleWebsocketEvent(_ payload: EventPayload) throws {
        if payload.eventType == .memberRemoved {
            try handleMemberRemovedEvent(payload)
            return
        }
        throw E2eeSyncApplyError.unsupportedEvent(type: payload.eventType.rawValue)
    }

    /// Handles a member.removed event received during E2EE sync.
    /// Called on `MlsMutationExecutor`.
    /// - Parameter payload: The event payload for the member removal.
    private func handleMemberRemovedEvent(_ payload: EventPayload) throws {
        let event = try MemberRemovedEventDTO(from: payload)
        let targetUserId = event.member.userId
        let cidString = event.cid.rawValue

        if isObsoleteMemberRemoval(cid: event.cid, userId: targetUserId, removedAt: event.createdAt) {
            log.debug("[MLS] state=member_removed_ignored reason=newer_membership source=scope_websocket", subsystems: .mls)
            return
        }

        if targetUserId == mlsClient.userId {
            if mlsClient.isGroupLoaded(cid: cidString) || mlsClient.hasRetiredLegacyBinding(cid: cidString) {
                try deleteGroup(cid: cidString)
            }
            try deleteGroups(cids: event.topicCids.map { $0.rawValue })
            log.debug("[E2E] state=local_group_deleted reason=current_user_removed", subsystems: .mls)
        } else if event.selfRemove == true {
            try database.writeAndWait { session in
                session.savePendingRemoveMember(userId: targetUserId, channelCid: cidString)
            }
            log.debug("[E2E] state=pending_eviction_saved reason=member_self_left", subsystems: .mls)

            // Sync only records the ghost. A future membership mutation may bundle it.
        }
    }
    
    // MARK: - Sync Event Handlers

    /// Handles a `reaction` sync event by saving/updating the reaction snapshot in the database.
    /// Called on `MlsMutationExecutor`.
    private func handleReactionSyncEvent(_ data: ReactionSyncData) throws {
        log.debug("[E2eSync] state=metadata_apply_started type=reaction", subsystems: .mls)
        try database.writeAndWait { session in
            // Save the message first so the reaction has a target
            try session.saveMessage(payload: data.message, for: data.cid, syncOwnReactions: true, cache: nil)
            // Save the reaction (creates or updates)
            try session.saveReaction(payload: data.reaction, cache: nil)
        }
    }

    /// Handles a `message_deleted` sync event by removing the message from local cache.
    /// Called on `MlsMutationExecutor`.
    private func handleMessageDeletedSyncEvent(_ data: MessageDeletedSyncData) throws {
        log.debug("[E2eSync] state=metadata_apply_started type=message_deleted", subsystems: .mls)
        try database.writeAndWait { session in
            // Save the message payload which includes deletedAt being set
            try session.saveMessage(payload: data.message, for: data.cid, syncOwnReactions: false, cache: nil)
        }
    }

    /// Handles a `message_updated` sync event by decrypting the latest snapshot and upserting it.
    /// Called on `MlsMutationExecutor`.
    func handleMessageUpdatedSyncEvent(_ data: MessageUpdatedSyncData, cid: ChannelId) throws {
        try performMlsMutation(cidString: mlsGroupCid(for: cid).rawValue) {
            try self.applyMessageUpdatedSyncEvent(data, cid: cid)
        }
    }

    private func applyMessageUpdatedSyncEvent(_ data: MessageUpdatedSyncData, cid: ChannelId) throws {
        let messageId = data.message.id
        let effectiveCid = mlsGroupCid(for: cid)
        guard data.cid == nil || data.cid == cid || (cid.type == .topic && data.cid == effectiveCid) else {
            throw E2eeArchiveError.invalidData
        }
        log.debug("[E2eSync] state=metadata_apply_started type=message_updated", subsystems: .mls)

        // Check if the message has encrypted data that may need re-decryption
        if let encryptedBytes = data.message.encryptedData {
            let encryptedData = Data(encryptedBytes)
            // Save the updated message payload. Do NOT delete the decrypted cache here — a
            // `message_updated` sync event is often a non-content change (reaction/pin/read/
            // re-delivery) that carries the original, already-consumed ciphertext; re-decrypting
            // it would fail and regress the message to the "encrypted" placeholder.
            // See reDecryptUpdatedMessageSync.
            try database.writeAndWait { session in
                try session.saveMessage(payload: data.message, for: cid, syncOwnReactions: false, cache: nil)
            }
            try reDecryptUpdatedMessageSync(
                messageId: messageId,
                encryptedData: encryptedData,
                cid: cid,
                receiveSource: .scopeSync,
                expectedEnvelope: data.message.e2eeReceivedEnvelope
            )
        } else {
            // No encrypted data — just save the message payload directly
            try database.writeAndWait { session in
                try session.saveMessage(payload: data.message, for: cid, syncOwnReactions: false, cache: nil)
            }
        }
    }

    /// Handles a `message_pin` sync event by patching the pin/unpin state on the message.
    /// Called on `MlsMutationExecutor`.
    private func handleMessagePinSyncEvent(_ data: MessagePinSyncData, cid: ChannelId) throws {
        log.debug("[E2eSync] state=metadata_apply_started type=message_pin", subsystems: .mls)
        try database.writeAndWait { session in
            // Save the message which includes pin fields (pinnedAt, pinnedBy, pinExpires)
            try session.saveMessage(payload: data.message, for: cid, syncOwnReactions: false, cache: nil)
        }
    }

    /// Handles a `member_removed` sync event.
    /// If `selfRemove` is true, queues a pending ghost for composite cleanup.
    /// If `selfRemove` is false, treats as admin kick.
    /// Called on `MlsMutationExecutor`.
    /// - Parameters:
    ///   - data: The member removal data (member + selfRemove flag).
    ///   - cid: The channel ID from the sync envelope.
    private func handleMemberRemovedSyncEvent(_ data: MemberRemovedSyncData, cid: ChannelId, removedAt: Date) throws {
        guard let member = data.memberContainer.member else {
            throw E2eeSyncApplyError.missingMember
        }

        let userId = member.userId
        let cidString = cid.rawValue

        if isObsoleteMemberRemoval(cid: cid, userId: userId, removedAt: removedAt) {
            log.debug("[MLS] state=member_removed_ignored reason=newer_membership source=scope_sync", subsystems: .mls)
            return
        }

        if userId == mlsClient.userId {
            retireInventoryChannel(cid)
            membershipRefresh?.invalidate(cid)
            // Current user was removed → delete local MLS group and stop E2EE for this channel.
            let trace = E2eeJoinTrace.Context(cid: cidString)
            let groupLoaded = mlsClient.isGroupLoaded(cid: cidString)
            trace.info(
                stage: "current_user_removed",
                source: "scope_sync",
                receipt: joinReceiptTraceStatus(for: cidString),
                groupLoaded: groupLoaded
            )
            let needsCleanup = groupLoaded || mlsClient.hasRetiredLegacyBinding(cid: cidString)
            if needsCleanup {
                try deleteGroup(cid: cidString)
            }
            trace.info(
                stage: "local_group_delete_finished",
                source: "scope_sync",
                result: needsCleanup ? "deleted" : "already_missing",
                receipt: joinReceiptTraceStatus(for: cidString),
                groupLoaded: mlsClient.isGroupLoaded(cid: cidString)
            )
            log.debug("[E2eSync] state=local_group_deleted reason=current_user_removed", subsystems: .mls)
        } else if data.selfRemove {
            // Another member self-removed → queue ghost cleanup.
            try database.writeAndWait { session in
                session.savePendingRemoveMember(userId: userId, channelCid: cidString)
            }
            log.debug("[E2eSync] state=pending_eviction_saved reason=member_self_left", subsystems: .mls)

            // Sync records the ghost only; it never submits a drain-only commit.
        }
        // Admin kick: do nothing extra — standard remove flow includes the MLS commit.
    }

    /// Handles an invite respond-back sync event (accepted, rejected, messaging_rejected, messaging_skipped).
    /// Triggers E2E channel sync when MLS is enabled, matching the websocket event behavior.
    /// Called on `MlsMutationExecutor`.
    /// - Parameters:
    ///   - data: The invite respond data (mlsEnabled, member, topicCids).
    ///   - cid: The channel ID from the sync envelope.
    private func handleInviteRespondSyncEvent(
        _ data: InviteRespondSyncData,
        cid: ChannelId,
        accepted: Bool = false
    ) {
        guard data.mlsEnabled else { return }
        let trace = E2eeJoinTrace.Context(cid: cid.rawValue)
        // This event is already in the ordered sync being applied. Unlike a new
        // realtime wakeup it cannot request another read of that same transport.
        let bootstrapping = bootstrapQueue.contains(mlsGroupCid(for: cid))
        if bootstrapping {
            trace.info(
                stage: "invite_response_received",
                source: "scope_sync",
                result: "coalesced",
                reason: "bootstrap_active",
                receipt: joinReceiptTraceStatus(for: cid.rawValue),
                groupLoaded: mlsClient.isGroupLoaded(cid: cid.rawValue),
                deferredSync: true
            )
            log.debug("[E2eSync] state=invite_sync_coalesced reason=bootstrap", subsystems: .mls)
            return
        }
        trace.info(
            stage: "invite_response_received",
            source: "scope_sync",
            result: "scope_sync_requested",
            receipt: joinReceiptTraceStatus(for: cid.rawValue),
            groupLoaded: mlsClient.isGroupLoaded(cid: cid.rawValue),
            deferredSync: false
        )
        log.debug("[E2eSync] state=invite_response_processing", subsystems: .mls)
        if accepted, data.memberContainer.member?.userId == mlsClient.userId {
            reconcileAcceptedMembership(in: cid)
        } else if accepted {
            enqueueBootstrap(for: cid)
        } else {
            performE2eChannelSync(cid: cid, telemetryTrigger: .channelGap)
        }
    }

    // MARK: - System Message Handling
    
    /// Handles a system message received during E2EE sync.
    /// Called on `MlsMutationExecutor`. System messages are plain-text and do not require MLS decryption.
    /// - Parameters:
    ///   - data: The application event data with `type == .system`.
    ///   - cid: The channel this message belongs to.
    private func handleSystemMessage(_ data: E2eSyncApplicationData, cid: ChannelId) {
        // Explicit supported no-op: Bellboy system events carry no MLS state transition and the
        // existing iOS message store has no system-message projection. Keeping this branch typed
        // allows the durable inbox to advance without treating the event as an unknown success.
        log.debug(
            "[E2E] state=system_message_received has_text=\(data.text?.isEmpty == false)",
            subsystems: .mls
        )
    }
    
    /// Synchronous decryption body. Must only be called from `MlsMutationExecutor`.
    /// External callers should use `decryptMessagePayload` which enqueues this onto the queue.
    private func decryptMessagePayloadSync(
        messageId: MessageId,
        encryptedData: Data,
        cid: ChannelId,
        receiveSource: E2eeAttachmentReceiveSource,
        expectedEnvelope: E2eeReceivedMessageEnvelope? = nil,
        completion: ((_ result: Result<E2ePayload, Error>) -> Void)? = nil
    ) {
        do {
            completion?(.success(try decryptMessagePayloadSyncThrowing(
                messageId: messageId,
                encryptedData: encryptedData,
                cid: cid,
                receiveSource: receiveSource,
                expectedEnvelope: expectedEnvelope
            )))
        } catch {
            log.error(
                "[MLS] state=message_decrypt_failed \(PrivacySafeLogMetadata.errorFields(error))"
            )
            completion?(.failure(error))
        }
    }

    /// Same crash-safe plaintext-first flow as `decryptMessagePayloadSync`, but exposes a
    /// synchronous success boundary to the durable sync inbox.
    private func decryptMessagePayloadSyncThrowing(
        messageId: MessageId,
        encryptedData: Data,
        cid: ChannelId,
        receiveSource: E2eeAttachmentReceiveSource,
        expectedEnvelope: E2eeReceivedMessageEnvelope? = nil,
        incomingUpdatedAt: Date? = nil
    ) throws -> E2ePayload {
        MlsIncomingTrace.record(.decryptStarted, uuid: messageId, ciphertext: encryptedData)
        let presentation = database.persistentStoreCoordinator.encryptedMessageStates
        let key = EncryptedMessageStateStore.Key(cid: cid.rawValue, id: messageId, ciphertext: encryptedData)
        var nativeAtExpectedEpoch = false
        var observedLocalEpoch: Int64?
        var observedMessageEpoch: Int64?
        do {
            let result = try decryptMessagePayloadBody(messageId: messageId, encryptedData: encryptedData,
                cid: cid, receiveSource: receiveSource, expectedEnvelope: expectedEnvelope,
                incomingUpdatedAt: incomingUpdatedAt,
                beforeNative: { localEpoch, messageEpoch in
                    observedLocalEpoch = Int64(localEpoch)
                    observedMessageEpoch = messageEpoch
                    nativeAtExpectedEpoch = messageEpoch.map { $0 >= 0 && UInt64($0) == localEpoch } ?? false
                    if nativeAtExpectedEpoch { presentation.begin(key) }
                })
            presentation.set(.encrypted, for: key)
            return result
        } catch {
            let state = EncryptedMessageFailurePresentation.state(for: error, nativeAtExpectedEpoch: nativeAtExpectedEpoch)
            presentation.set(state, for: key)
            // For `.scopeSync`, `applyDurableEvent` decides terminal quarantine AFTER giving
            // `trySameEpochLkgSelfRescue` a chance to rescue same-epoch `TooDistantInThePast`.
            // For direct / realtime decrypt paths, persist Option A terminal unavailability here.
            if receiveSource != .scopeSync {
                let isTerminal = state == .unavailable
                    || E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(
                        error,
                        localEpoch: observedLocalEpoch,
                        incomingEpoch: observedMessageEpoch
                    )
                if isTerminal {
                    markMessagesTerminallyUnavailable([messageId])
                    presentation.set(.unavailable, for: key)
                }
            }
            MlsIncomingTrace.record(.decryptFailed, uuid: messageId, ciphertext: encryptedData, error: error)
            throw error
        }
    }

    private func decryptMessagePayloadBody(
        messageId: MessageId, encryptedData: Data, cid: ChannelId,
        receiveSource: E2eeAttachmentReceiveSource,
        expectedEnvelope: E2eeReceivedMessageEnvelope?,
        incomingUpdatedAt: Date? = nil,
        beforeNative: (UInt64, Int64?) -> Void
    ) throws -> E2ePayload {
        // Re-check the DB cache — a prior operation may have populated it.
        // Read on the background read-only context so the decrypt hot path never
        // hops to (and blocks on) the main-queue `viewContext`, and never on
        // `backgroundReadOnlyContext` (which a synchronous send may be blocking).
        var cachedPayload: E2ePayload?
        var cachedCiphertextHash: Data?
        var messageEpoch: Int64?
        let readContext = e2eReadContext
        readContext.performAndWait {
            messageEpoch = MessageDTO.load(id: messageId, context: readContext)?.mlsEpoch
            if let dto = MessageDecryptDTO.load(messageId: messageId, context: readContext) {
                cachedPayload = try? dto.asPayload()
                cachedCiphertextHash = dto.ciphertextHash
            }
        }
        
        if let cached = cachedPayload {
            // A crash can leave plaintext committed while the provider still contains the old
            // ratchet state. Replay once to finish that write; a consumed-secret error proves the
            // provider save had already completed before the crash.
            do {
                let group = try mlsClient.loadGroup(with: mlsGroupCid(for: cid).rawValue)
                beforeNative(group.epoch(), messageEpoch)
                let processed = try mlsClient.processApplicationMessage(data: encryptedData, in: group)
                MlsIncomingTrace.record(.decryptSucceeded, uuid: messageId, ciphertext: encryptedData)
                let authenticatedPayload = try persistProcessedApplicationMessage(
                    processed,
                    messageId: messageId,
                    encryptedData: encryptedData,
                    cid: cid,
                    group: group,
                    receiveSource: receiveSource,
                    expectedEnvelope: expectedEnvelope,
                    incomingUpdatedAt: incomingUpdatedAt
                )
                return authenticatedPayload
            } catch {
                guard E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
                    error: error,
                    cachedCiphertextHash: cachedCiphertextHash,
                    ciphertext: encryptedData
                ) else { throw error }
                try validateCachedPayload(cached, expectedEnvelope: expectedEnvelope)
                let expectedHash = Data(SHA256.hash(data: encryptedData))
                try? database.writeAndWait { session in
                    if let context = session as? NSManagedObjectContext,
                       let messageDTO = session.message(id: messageId),
                       messageDTO.decryptedMessage == nil,
                       let decryptDTO = MessageDecryptDTO.load(messageId: messageId, context: context),
                       decryptDTO.ciphertextHash == expectedHash {
                        decryptDTO.message = messageDTO
                        if !cached.text.isEmpty {
                            messageDTO.text = cached.text
                        }
                    }
                }
                e2eeAttachmentReceiveCoordinator.hydratePreviews(
                    payload: cached,
                    messageId: messageId,
                    cid: cid,
                    source: .replayRecovery
                )
                return cached
            }
        }
        
        // No cache — run MLS decrypt. A topic message is encrypted with its parent
        // channel's MLS group, so resolve the topic cid to the group-owning cid first.
        let group = try mlsClient.loadGroup(with: mlsGroupCid(for: cid).rawValue)
        beforeNative(group.epoch(), messageEpoch)
        log.debug("[MLS] Current group epoch: \(group.epoch())", subsystems: .mls)
        let processed = try mlsClient.processApplicationMessage(data: encryptedData, in: group)
        MlsIncomingTrace.record(.decryptSucceeded, uuid: messageId, ciphertext: encryptedData)
        let authenticatedPayload = try persistProcessedApplicationMessage(
            processed,
            messageId: messageId,
            encryptedData: encryptedData,
            cid: cid,
            group: group,
            receiveSource: receiveSource,
            expectedEnvelope: expectedEnvelope,
            incomingUpdatedAt: incomingUpdatedAt
        )
        return authenticatedPayload
    }

    private func validateCachedPayload(
        _ payload: E2ePayload,
        expectedEnvelope: E2eeReceivedMessageEnvelope?
    ) throws {
        guard let expectedEnvelope else { return }
        guard expectedEnvelope.requiresAAD else {
            guard payload.authenticatedMetadata == nil,
                  payload.e2eeAttachments.isEmpty else {
                throw E2eeMessageAADError.authenticatedMetadataMismatch
            }
            return
        }
        guard let metadata = payload.authenticatedMetadata else {
            throw E2eeMessageAADError.authenticatedMetadataMismatch
        }
        let expectedIds = try E2eeMessageAADV1.canonicalAttachmentIds(
            expectedEnvelope.attachmentIds
        )
        guard metadata.forwardCid == expectedEnvelope.forwardCid,
              metadata.forwardMessageId == expectedEnvelope.forwardMessageId,
              metadata.forwardParentCid == expectedEnvelope.forwardParentCid,
              metadata.attachmentIds == expectedIds else {
            throw E2eeMessageAADError.authenticatedMetadataMismatch
        }
        try payload.e2eeAttachments.verifyCanonicalAttachmentIds(expectedIds)
    }

    /// Re-attempts decryption for messages in `cid` that still hold ciphertext but have
    /// no cached plaintext yet. Called after a commit/welcome advances the group epoch so
    /// messages that arrived *before* their epoch's protocol message self-heal, instead of
    /// being stuck on the "encrypted" placeholder until the user leaves and re-opens the
    /// channel. Idempotent: messages already decrypted (cache present) are skipped.
    private func reDecryptPendingMessages(in cid: ChannelId, trigger: String = "epoch_advanced") {
        let context = e2eReadContext
        let scope = mlsGroupCid(for: cid)
        let assertOwner = captureRetainedHistoryOwner()
        let isForegroundScope = activePrioritySyncCid(in: [scope.rawValue, cid.rawValue]) != nil
        var pending: [(id: MessageId, data: Data, cid: ChannelId)] = []
        let firstEpoch = firstDecryptableEpoch(for: scope)
        context.performAndWait {
            context.refreshAllObjects()
            let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
            if let firstEpoch {
                request.predicate = NSPredicate(
                    format: "(cid == %@ OR channel.e2eeGroupId == %@ OR channel.parentcid == %@) AND encryptedData != nil AND decryptedMessage == nil AND mlsEpoch >= %lld",
                    scope.rawValue, scope.rawValue, scope.rawValue,
                    firstEpoch
                )
            } else {
                request.predicate = NSPredicate(
                    format: "(cid == %@ OR channel.e2eeGroupId == %@ OR channel.parentcid == %@) AND encryptedData != nil AND decryptedMessage == nil",
                    scope.rawValue, scope.rawValue, scope.rawValue
                )
            }
            request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.createdAt, ascending: true),
                NSSortDescriptor(keyPath: \MessageDTO.id, ascending: true)]
            guard let results = try? context.fetch(request) else { return }
            pending = results.compactMap { dto in
                guard let data = dto.encryptedData, let rawCid = dto.cid, let route = try? ChannelId(cid: rawCid),
                      dto.channel?.mlsGroupCid == scope.rawValue else { return nil }
                return (dto.id, data, route)
            }
        }
        guard !pending.isEmpty else { return }
        log.debug(
            "[MLS] state=pending_redecrypt_started message_count=\(pending.count) reason=\(trigger)",
            subsystems: .mls
        )
        let total = pending.count
        let lock = NSLock()
        var succeeded = 0
        var completed = 0
        for item in pending {
            let op = BlockOperation { [weak self] in
                guard let self else { return }
                var ok = false
                do {
                    try assertOwner()
                    try self.receiveStoredRealtimeApplication(messageId: item.id,
                        encryptedData: item.data, cid: item.cid, assertOwner: assertOwner)
                    ok = true
                } catch {
                    log.error("[MLS] state=realtime_decrypt_failed action=retain_ciphertext "
                        + PrivacySafeLogMetadata.errorFields(error), subsystems: .mls)
                }
                lock.lock()
                if ok { succeeded += 1 }
                completed += 1
                let done = completed == total
                let finalCount = succeeded
                lock.unlock()
                if done && finalCount > 0 {
                    log.info(
                        "mls_telemetry event=instant_redecrypt_count scope=\(scope.rawValue) count=\(finalCount) trigger=\(trigger)",
                        subsystems: .mls
                    )
                }
            }
            op.queuePriority = isForegroundScope ? .high : .normal
            enqueueGroupOperation(op, cidString: scope.rawValue)
        }
    }

    /// Rolls `cid` back to its verified rolling LKG backup and immediately triggers durable inbox + pending ciphertext re-decryption.
    @discardableResult
    func recoverScopeFromLkgAndReplay(cid: ChannelId, reason: String) -> MlsLkgRestoreResult {
        let scope = mlsGroupCid(for: cid)
        let result = (try? performMlsMutation(cidString: scope.rawValue) {
            self.mlsClient.recoverScopeFromLkgBackup(cid: scope.rawValue, reason: reason)
        }) ?? MlsLkgRestoreResult(restored: false, decision: .applyFailed, cursor: nil, epoch: nil, trigger: nil)
        if result.restored {
            scheduleDurableDrain(cid: scope, cidString: scope.rawValue, resetProtocolBlock: true)
            reDecryptPendingMessages(in: scope, trigger: "lkg_rollback")
        }
        return result
    }

    private func applyE2eSyncProtocolEvent(
        _ data: E2eSyncProtocolData,
        accountId: String,
        eventId: String,
        envelope: E2eSyncEventEnvelope,
        cidString: String
    ) throws -> E2eeSyncApplyDisposition {
        let commitHash = data.commit.map { SHA256.hash(data: Data($0)).prefix(6).map { String(format: "%02x", $0) }.joined() } ?? "none"
        log.info(
            "mls_membership_trace stage=protocol event_id=\(eventId) epoch=\(data.epoch) "
                + "sender_user=\(data.user.userId) sender_device=\(data.deviceId ?? "none") commit_hash=\(commitHash)",
            subsystems: .mls
        )
        let trace = E2eeJoinTrace.Context(cid: cidString)
        let targetedAtCurrentUser = data.targetUserIds.map { targetUserIds in
            mlsClient.userId.map(targetUserIds.contains) ?? false
        }
        let localGeneration = mlsClient.loadGenerationMarker(cid: cidString)?.generation ?? 0
        let incomingGeneration = UInt64(data.groupGeneration)
        if incomingGeneration < localGeneration {
            return .requiresCursorAdvance
        }
        trace.info(
            stage: "protocol_apply_started",
            source: "scope_sync",
            protocolType: data.type.rawValue,
            receipt: joinReceiptTraceStatus(for: cidString),
            groupLoaded: mlsClient.isGroupLoaded(cid: cidString),
            targetedAtCurrentUser: targetedAtCurrentUser,
            eventEpoch: data.epoch
        )
        switch data.type {
            case .commit, .externalCommit:
                if incomingGeneration > localGeneration {
                    // This device did not install the reset Welcome. It must discover the
                    // authoritative generation and external-join; processing with the old
                    // provider would cross generation namespaces.
                    return .requiresCursorAdvance
                }
                // The rollout control is evaluated before every commit disposition. In
                // particular, a missing local group is not proof that the commit was already
                // applied and therefore must not advance the durable cursor while replay is off.
                guard mlsRolloutControls.historicalReplayEnabled else {
                    emitMlsRolloutMetric(
                        .init(
                            name: .delayedCommit,
                            outcome: .disabled,
                            reason: .historicalReplayDisabled
                        )
                    )
                    throw E2eeSyncApplyError.invalidCommit(
                        reason: "historical replay disabled by rollout control"
                    )
                }
                // A device without this group is not a recipient of historical commits. Its
                // canonical join artifact is a matching Welcome; otherwise bootstrap falls back
                // to current GroupInfo. Marking the commit safe prevents it from blocking the
                // later Welcome in the same ordered scope page.
                    guard mlsClient.isGroupLoaded(cid: cidString) else {
                    if data.type == .externalCommit,
                       data.epoch >= 0,
                       let receipt = try durableInboxStore.localJoinReceiptProof(accountId: accountId, scopeCid: cidString),
                       receipt.epoch == UInt64(data.epoch), let commit = data.commit,
                       receipt.commitHash == Data(SHA256.hash(data: Data(commit))),
                       let pending = mlsClient.loadPendingGenerationJoin(cid: cidString),
                       pending.candidateFenceVersion == 1, pending.generation == incomingGeneration,
                       pending.epoch == UInt64(data.epoch) {
                        // The server can publish our exact commit before its receipt callback
                        // activates the isolated candidate. This is a current join obligation,
                        // not pre-join history. Keep the protocol prefix durable; the existing
                        // post-activation sync will verify/finalize it and retry applications.
                        throw E2eeSyncApplyError.invalidCommit(reason: "external_join_activation_pending")
                    }
                    // A realtime WebSocket commit can arrive before this scope has ever
                    // fetched an ordered server sync page (fetchCursor == nil). Never mark
                    // that future commit applied before bootstrap/Welcome sync fetches the
                    // earlier Welcome; once persistPage sets fetchCursor, pre-Welcome commits
                    // in an ordered server page still safely advance past group_missing.
                    if try durableInboxStore.fetchCursor(accountId: accountId, scopeCid: cidString) == nil {
                        trace.info(
                            stage: "commit_deferred",
                            source: "scope_sync",
                            protocolType: data.type.rawValue,
                            result: "awaiting_welcome_admission",
                            reason: "unfetched_scope_group_missing",
                            receipt: joinReceiptTraceStatus(for: cidString),
                            groupLoaded: false,
                            eventEpoch: data.epoch
                        )
                        log.debug("[E2eSync] state=commit_deferred reason=unfetched_scope_group_missing", subsystems: .mls)
                        return .awaitingWelcomeAdmission
                    }
                    trace.info(
                        stage: "commit_skipped",
                        source: "scope_sync",
                        protocolType: data.type.rawValue,
                        result: "cursor_advance",
                        reason: "group_missing",
                        receipt: joinReceiptTraceStatus(for: cidString),
                        groupLoaded: false,
                        eventEpoch: data.epoch
                    )
                    log.debug("[E2eSync] state=commit_skipped reason=group_missing", subsystems: .mls)
                    return .requiresCursorAdvance
                }
                guard let bytes = data.commit else {
                    throw E2eeSyncApplyError.missingProtocolPayload(type: data.type)
                }
                let commitData = Data(bytes)
                let ciphertextHash = Data(SHA256.hash(data: commitData))
                guard data.epoch > 0 else {
                    let localEpoch = try self.mlsClient.loadGroup(with: cidString).epoch()
                    if E2eeCommitEpochAction.isStaleExternalCommit(
                        protocolType: data.type,
                        localEpoch: localEpoch,
                        eventEpoch: data.epoch,
                        hasDurableProof: false,
                        receiptMatches: false,
                        isOwnCommit: false,
                        isOperationalGroup: !mlsClient.hasNonOperationalGroup(cid: cidString)
                    ) {
                        try durableInboxStore.markCommitSuperseded(
                            accountId: accountId,
                            scopeCid: cidString,
                            envelope: envelope,
                            ciphertextHash: ciphertextHash,
                            targetEpoch: 0
                        )
                        durableApplyLock.lock()
                        blockedDurableScopes.remove(cidString)
                        durableApplyLock.unlock()
                        log.warning(
                            "[E2eSync] state=stale_external_commit_superseded target_epoch=0 local_epoch=\(localEpoch)",
                            subsystems: .mls
                        )
                        return .cursorAdvancedAtomically
                    }
                    throw E2eeSyncApplyError.epochMismatch(local: localEpoch, event: data.epoch)
                }
                let targetEpoch = UInt64(data.epoch)
                let existingProof = try durableInboxStore.commitPersistenceProof(
                    accountId: accountId,
                    scopeCid: cidString,
                    eventId: eventId
                )
                if let existingProof {
                    guard existingProof.ciphertextHash == ciphertextHash,
                          existingProof.targetEpoch == targetEpoch else {
                        throw E2eeSyncApplyError.invalidCommit(
                            reason: "ciphertext hash or target epoch does not match durable proof"
                        )
                    }
                }

                var group = try self.mlsClient.loadGroup(with: cidString)
                if try self.reconcileMembershipProtocolBeforeApply(cid: ChannelId(cid: cidString), epoch: data.epoch, commit: commitData) {
                        try durableInboxStore.markCommitStatePersisted(accountId: accountId, scopeCid: cidString,
                            eventId: eventId, ciphertextHash: ciphertextHash, targetEpoch: targetEpoch)
                        return .requiresCursorAdvance
                }
                group = try self.mlsClient.loadGroup(with: cidString)
                let localEpoch = group.epoch()
                let receipt = try durableInboxStore.localJoinReceiptProof(
                    accountId: accountId,
                    scopeCid: cidString
                )
                let receiptMatches = receipt.map {
                    $0.status == .merged &&
                        $0.commitHash == ciphertextHash &&
                        $0.epoch == targetEpoch &&
                        $0.requestDeviceId == data.deviceId &&
                        data.user.id == accountId
                } ?? false
                let epochAction = E2eeCommitEpochAction.resolve(
                    localEpoch: localEpoch,
                    targetEpoch: targetEpoch
                )
                let epochActionName: String
                switch epochAction {
                case .supersedeHistorical: epochActionName = "supersede_historical"
                case .finalizeActive: epochActionName = "finalize_active"
                case .processNext: epochActionName = "process_next"
                case .blockGap: epochActionName = "block_gap"
                }
                trace.info(
                    stage: "commit_epoch_classified",
                    source: "scope_sync",
                    protocolType: data.type.rawValue,
                    result: epochActionName,
                    receipt: joinReceiptTraceStatus(for: cidString),
                    groupLoaded: true,
                    eventEpoch: data.epoch,
                    localEpoch: localEpoch
                )
                switch epochAction {
                case .supersedeHistorical:
                    if data.type == .externalCommit, receiptMatches,
                       let deviceId = data.deviceId, deviceId == mlsClient.currentDeviceId,
                       mlsClient.loadPendingGenerationJoin(cid: cidString) == nil,
                       let marker = mlsClient.loadGenerationMarker(cid: cidString), marker.status == "active",
                       marker.generation == incomingGeneration,
                       (incomingGeneration == 0 || (marker.groupId != nil && marker.groupId == data.groupId.map { Data($0) })),
                       !mlsClient.hasNonOperationalGroup(cid: cidString) {
                        // The exact merged receipt proves our accepted candidate was installed.
                        // A later realtime Commit may advance that installed group before the
                        // first catch-up returns our join event. Preserve the original boundary
                        // and finalize through the same atomic cursor/receipt transaction; do
                        // not reapply the older Commit or treat other historical bytes as proof.
                        try durableInboxStore.markCommitProofPersisted(
                            accountId: accountId, scopeCid: cidString, eventId: eventId,
                            ciphertextHash: ciphertextHash, targetEpoch: targetEpoch
                        )
                        try durableInboxStore.markCommitStatePersisted(
                            accountId: accountId, scopeCid: cidString, eventId: eventId,
                            ciphertextHash: ciphertextHash, targetEpoch: targetEpoch
                        )
                        return .finalizeExternalJoin(
                            commitHash: ciphertextHash, epoch: targetEpoch,
                            deviceId: deviceId, requireReceipt: true
                        )
                    }
                    try self.markMembershipCanonicalPersisted(cid: ChannelId(cid: cidString), epoch: data.epoch, commit: commitData)
                    try durableInboxStore.markCommitSuperseded(
                        accountId: accountId,
                        scopeCid: cidString,
                        envelope: envelope,
                        ciphertextHash: ciphertextHash,
                        targetEpoch: targetEpoch
                    )
                    durableApplyLock.lock()
                    blockedDurableScopes.remove(cidString)
                    durableApplyLock.unlock()
                    log.warning(
                        "[E2eSync] state=historical_commit_superseded target_epoch=\(targetEpoch) local_epoch=\(localEpoch)",
                        subsystems: .mls
                    )
                    return .cursorAdvancedAtomically
                case .finalizeActive:
                    break
                case .processNext:
                    break
                case .blockGap:
                    throw E2eeSyncApplyError.epochMismatch(local: localEpoch, event: data.epoch)
                }

                try durableInboxStore.markCommitProofPersisted(
                    accountId: accountId,
                    scopeCid: cidString,
                    eventId: eventId,
                    ciphertextHash: ciphertextHash,
                    targetEpoch: targetEpoch
                )
                if existingProof?.mlsStatePersisted == true,
                   localEpoch != targetEpoch {
                    throw E2eeSyncApplyError.invalidCommit(
                        reason: "provider epoch disagrees with completed durable proof"
                    )
                }
                if localEpoch == targetEpoch {
                    let isOwnCommit = data.deviceId.flatMap { eventDeviceId in
                        data.user.id == accountId &&
                            mlsClient.ownsDeviceId(eventDeviceId, userId: accountId)
                    } ?? false
                    if existingProof == nil, !receiptMatches, !isOwnCommit,
                       isWelcomeCompanionCommit(
                           cidString: cidString,
                           data: data,
                           envelope: envelope,
                           targetEpoch: targetEpoch,
                           incomingGeneration: incomingGeneration,
                           receipt: receipt
                       ) {
                        try durableInboxStore.markCommitSuperseded(
                            accountId: accountId,
                            scopeCid: cidString,
                            envelope: envelope,
                            ciphertextHash: ciphertextHash,
                            targetEpoch: targetEpoch
                        )
                        durableApplyLock.lock()
                        blockedDurableScopes.remove(cidString)
                        durableApplyLock.unlock()
                        log.warning(
                            "[E2eSync] state=welcome_companion_commit_superseded target_epoch=\(targetEpoch) local_epoch=\(localEpoch)",
                            subsystems: .mls
                        )
                        return .cursorAdvancedAtomically
                    }
                    if E2eeCommitEpochAction.isStaleExternalCommit(
                        protocolType: data.type,
                        localEpoch: localEpoch,
                        eventEpoch: data.epoch,
                        hasDurableProof: existingProof != nil,
                        receiptMatches: receiptMatches,
                        isOwnCommit: isOwnCommit,
                        isOperationalGroup: !mlsClient.hasNonOperationalGroup(cid: cidString)
                    ),
                       mlsClient.loadPendingGenerationJoin(cid: cidString) == nil,
                       (incomingGeneration == 0 || {
                           guard let marker = mlsClient.loadGenerationMarker(cid: cidString),
                                 marker.status == "active",
                                 marker.generation == incomingGeneration else { return false }
                           return marker.groupId != nil && marker.groupId == data.groupId.map({ Data($0) })
                       }()) {
                        try durableInboxStore.markCommitSuperseded(
                            accountId: accountId,
                            scopeCid: cidString,
                            envelope: envelope,
                            ciphertextHash: ciphertextHash,
                            targetEpoch: targetEpoch
                        )
                        durableApplyLock.lock()
                        blockedDurableScopes.remove(cidString)
                        durableApplyLock.unlock()
                        log.warning(
                            "[E2eSync] state=stale_external_commit_superseded target_epoch=\(targetEpoch) local_epoch=\(localEpoch)",
                            subsystems: .mls
                        )
                        return .cursorAdvancedAtomically
                    }
                    guard existingProof != nil || receiptMatches || isOwnCommit else {
                        throw E2eeSyncApplyError.invalidCommit(
                            reason: "target epoch is already active without a prior proof"
                        )
                    }
                    try durableInboxStore.markCommitStatePersisted(
                        accountId: accountId,
                        scopeCid: cidString,
                        eventId: eventId,
                        ciphertextHash: ciphertextHash,
                        targetEpoch: targetEpoch
                    )
                    try self.markMembershipCanonicalPersisted(cid: ChannelId(cid: cidString), epoch: data.epoch, commit: commitData)
                    log.debug("[MLS] Commit replay proven at epoch \(localEpoch)", subsystems: .mls)
                    if data.type == .externalCommit,
                       (receiptMatches || isOwnCommit),
                       let deviceId = data.deviceId {
                        trace.info(
                            stage: "external_commit_finalize_selected",
                            source: "scope_sync",
                            protocolType: data.type.rawValue,
                            result: "finalize_receipt_and_boundary",
                            receipt: joinReceiptTraceStatus(for: cidString),
                            groupLoaded: true,
                            eventEpoch: data.epoch,
                            localEpoch: localEpoch
                        )
                        return .finalizeExternalJoin(
                            commitHash: ciphertextHash,
                            epoch: targetEpoch,
                            deviceId: deviceId,
                            requireReceipt: receiptMatches
                        )
                    }
                    return .requiresCursorAdvance
                }

                log.debug("[MLS] Processing commit message", subsystems: .mls)
                let processed: MlsProcessedProtocolMessage
                do {
                    processed = try self.persistCanonicalMembershipProtocol(cid: ChannelId(cid: cidString),
                        group: group, epoch: data.epoch, commit: commitData, serverAcceptedAt: envelope.createdAt)
                } catch {
                    emitMlsRolloutMetric(
                        .init(name: .delayedCommit, outcome: .failure, reason: .processError)
                    )
                    throw error
                }
                guard case .commit(let metadata) = processed else {
                    throw E2eeSyncApplyError.invalidCommit(
                        reason: "OpenMLS returned a proposal for a commit envelope"
                    )
                }
                guard metadata.groupEpochAfter == targetEpoch,
                      group.epoch() == targetEpoch else {
                    throw E2eeSyncApplyError.epochMismatch(
                        local: metadata.groupEpochAfter,
                        event: data.epoch
                    )
                }
                try durableInboxStore.markCommitStatePersisted(
                    accountId: accountId,
                    scopeCid: cidString,
                    eventId: eventId,
                    ciphertextHash: ciphertextHash,
                    targetEpoch: targetEpoch
                )
                if let cid = try? ChannelId(cid: cidString) {
                    reDecryptPendingMessages(in: cid)
                }
                trace.info(
                    stage: "commit_applied",
                    source: "scope_sync",
                    protocolType: data.type.rawValue,
                    result: "state_persisted",
                    receipt: joinReceiptTraceStatus(for: cidString),
                    groupLoaded: true,
                    eventEpoch: data.epoch,
                    localEpoch: group.epoch()
                )
                mlsClient.captureVerifiedLkgBackup(
                    cid: cidString,
                    group: group,
                    cursor: MlsLkgCursorSnapshot(createdAt: envelope.createdAtRaw, eventId: envelope.eventId),
                    trigger: "commit_merged"
                )
                clearPendingLkgCoalescing(for: cidString)
                if let cid = try? ChannelId(cid: cidString) {
                    reDecryptPendingMessages(in: cid, trigger: "commit_merged")
                }
                return .requiresCursorAdvance
            case .welcome:
                if let targets = data.targetUserIds, !targets.contains(accountId) { return .requiresCursorAdvance }
                if let devices = data.targetDeviceIds, let device = mlsClient.currentDeviceId,
                   !devices.contains(device) { return .requiresCursorAdvance }
                let scope = try ChannelId(cid: cidString)
                switch welcomeAdmission(in: scope, accountId: accountId, eventDate: envelope.createdAt,
                    generation: data.groupGeneration, epoch: data.epoch) {
                case .waiting:
                    trace.info(stage: "welcome_deferred", source: "scope_sync", reason: "membership_pending",
                               eventEpoch: data.epoch)
                    return .awaitingWelcomeAdmission
                case .obsolete:
                    return .obsoleteWelcome
                case .admitted:
                    break
                }
                guard !self.shouldSkipWelcome(
                    cid: cidString,
                    incomingGeneration: data.groupGeneration,
                    incomingEpoch: data.epoch
                ) else {
                    trace.info(
                        stage: "welcome_skipped",
                        source: "scope_sync",
                        protocolType: data.type.rawValue,
                        result: "cursor_advance",
                        reason: "group_exists",
                        receipt: joinReceiptTraceStatus(for: cidString),
                        groupLoaded: true,
                        eventEpoch: data.epoch
                    )
                    log.debug("[MLS] state=welcome_skipped reason=group_exists", subsystems: .mls)
                    if let existingCid = try? ChannelId(cid: cidString) {
                        // A prior attempt may have persisted the group and then failed its Core
                        // Data normalization. Retry that durable metadata write before advancing
                        // the exact Welcome cursor.
                        try normalizeHistoricalApplicationsAndWait(cid: existingCid)
                    }
                    return .requiresCursorAdvance
                }
                trace.info(
                    stage: "welcome_processing",
                    source: "scope_sync",
                    protocolType: data.type.rawValue,
                    receipt: joinReceiptTraceStatus(for: cidString),
                    groupLoaded: false,
                    targetedAtCurrentUser: targetedAtCurrentUser,
                    eventEpoch: data.epoch
                )
                log.debug("[MLS] state=welcome_processing", subsystems: .mls)
                guard let welcome = data.welcome, let tree = data.ratchetTree else {
                    throw E2eeSyncApplyError.missingProtocolPayload(type: data.type)
                }
                let ratchetTree = try RatchetTree.fromBytes(data: Data(tree))
                do {
                    let group = try mlsClient.joinWithWelcome(
                        cid: cidString,
                        welcome: Data(welcome),
                        ratchetTree: ratchetTree,
                        generation: incomingGeneration,
                        groupId: data.groupId.map { Data($0) },
                        expectedEpoch: UInt64(exactly: data.epoch)
                    )
                    let preparedLegacyWelcome = try mlsClient.hasPreparedLegacyWelcome(cid: cidString)
                    try saveMlsGroupJoinedAtAndWait(cidString: cidString, epoch: group.epoch(),
                        welcomeAt: envelope.createdAt, requireChannel: preparedLegacyWelcome)
                    if preparedLegacyWelcome {
                        try mlsClient.finishLegacyWelcomeActivation(cid: cidString, welcome: Data(welcome), epoch: group.epoch())
                    }
                    try durableInboxStore.clearNoMatchingKeyPackageJoinPrerequisite(
                        accountId: accountId,
                        scopeCid: cidString
                    )
                    try durableInboxStore.reopenSkippedCommitsAfterWelcome(
                        accountId: accountId,
                        scopeCid: cidString,
                        welcomeCreatedAt: envelope.createdAt,
                        welcomeEventId: envelope.eventId
                    )
                    let localEpoch = try mlsClient.loadGroup(with: cidString).epoch()
                    trace.info(
                        stage: "welcome_joined",
                        source: "scope_sync",
                        protocolType: data.type.rawValue,
                        result: "anchor_persisted",
                        receipt: joinReceiptTraceStatus(for: cidString),
                        groupLoaded: true,
                        eventEpoch: data.epoch,
                        localEpoch: localEpoch
                    )
                    if let joinedCid = try? ChannelId(cid: cidString) {
                        try normalizeHistoricalApplicationsAndWait(cid: joinedCid)
                        reDecryptPendingMessages(in: joinedCid)
                    }
                } catch {
                    if isMissingKeyPackageError(error) {
                        // Expected on a reinstall/new device: the historical Welcome targets a
                        // KeyPackage owned by another installation. The bootstrap coordinator
                        // observes that no group was created and performs external join.
                        try durableInboxStore.recordNoMatchingKeyPackageJoinPrerequisite(
                            accountId: accountId,
                            scopeCid: cidString,
                            eventId: eventId
                        )
                        log.warning(
                            "[E2eSync] state=welcome_skipped reason=no_matching_keypackage",
                            subsystems: .mls
                        )
                        trace.info(
                            stage: "welcome_skipped",
                            source: "scope_sync",
                            protocolType: data.type.rawValue,
                            result: "external_join_required",
                            reason: "no_matching_keypackage",
                            receipt: joinReceiptTraceStatus(for: cidString),
                            groupLoaded: mlsClient.isGroupLoaded(cid: cidString),
                            eventEpoch: data.epoch
                        )
                        // Invite-time scope sync is also used outside bootstrap. Wake
                        // the existing coordinator after the prerequisite is durable;
                        // otherwise this new group waits until the next app startup.
                        let recoveryCid = try ChannelId(cid: cidString)
                        trace.info(
                            stage: "welcome_fallback_requested",
                            source: "scope_sync",
                            reason: "no_matching_keypackage",
                            groupLoaded: mlsClient.isGroupLoaded(cid: cidString)
                        )
                        enqueueBootstrap(for: recoveryCid)
                        return .requiresCursorAdvance
                    }
                    trace.failure(
                        stage: "welcome_join_failed",
                        source: "scope_sync",
                        error: error,
                        protocolType: data.type.rawValue,
                        receipt: joinReceiptTraceStatus(for: cidString),
                        groupLoaded: mlsClient.isGroupLoaded(cid: cidString),
                        eventEpoch: data.epoch
                    )
                    throw error
                }
                return .requiresCursorAdvance
            case .proposal:
                throw E2eeSyncApplyError.unsupportedEvent(type: "protocol.proposal")
        }
    }
    
    private func isWelcomeCompanionCommit(
        cidString: String,
        data: E2eSyncProtocolData,
        envelope: E2eSyncEventEnvelope,
        targetEpoch: UInt64,
        incomingGeneration: UInt64,
        receipt: E2eeDurableInboxStore.LocalJoinReceiptProof?
    ) -> Bool {
        guard data.type == .commit,
              receipt == nil,
              mlsClient.loadPendingGenerationJoin(cid: cidString) == nil,
              !mlsClient.hasNonOperationalGroup(cid: cidString),
              targetEpoch <= UInt64(Int64.max) else {
            return false
        }
        if incomingGeneration > 0 {
            guard let marker = mlsClient.loadGenerationMarker(cid: cidString),
                  marker.status == "active",
                  marker.generation == incomingGeneration,
                  let markerGroupId = marker.groupId,
                  let incomingGroupId = data.groupId.map({ Data($0) }),
                  markerGroupId == incomingGroupId else {
                return false
            }
        }
        var joinedAt: Date?
        var firstEpoch: Int64?
        e2eReadContext.performAndWait {
            let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
            request.predicate = NSPredicate(format: "cid == %@", cidString)
            request.fetchLimit = 1
            request.returnsObjectsAsFaults = false
            request.includesPendingChanges = false
            if let dto = try? e2eReadContext.fetch(request).first {
                joinedAt = dto.mlsGroupJoinedAt?.bridgeDate
                firstEpoch = dto.mlsFirstDecryptableEpoch?.int64Value
            }
        }
        guard let firstEpoch, firstEpoch == Int64(targetEpoch),
              let joinedAt,
              abs(joinedAt.timeIntervalSince(envelope.createdAt)) < 0.001 else {
            return false
        }
        return true
    }

    private func saveSyncCursors(_ cursors: [String: ScopeSyncCursorPayload]) {
        saveE2eSyncCursorsToUserDefaults(cursors)
    }

    private func isMissingKeyPackageError(_ error: Error) -> Bool {
        guard let mlsError = error as? MlsError else { return false }
        if case .NoMatchingKeyPackage = mlsError { return true }
        return false
    }
    
    /// Records the server timestamp and first decryptable epoch of a successful Welcome.
    private func saveMlsGroupJoinedAt(cidString: String, epoch: UInt64, welcomeAt: Date,
                                      completion: @escaping (Error?) -> Void) {
        database.write { session in
            try self.persistWelcomeAnchor(in: session, cidString: cidString, epoch: epoch,
                welcomeAt: welcomeAt, requireChannel: false)
        } completion: { error in
            if let error {
                log.error(
                    "[E2eSync] state=group_join_timestamp_save_failed "
                        + PrivacySafeLogMetadata.errorFields(error),
                    subsystems: .mls
                )
            }
            completion(error)
        }
    }

    private func saveMlsGroupJoinedAtAndWait(cidString: String, epoch: UInt64, welcomeAt: Date,
                                             requireChannel: Bool) throws {
        try database.writeAndWait { session in
            try self.persistWelcomeAnchor(in: session, cidString: cidString, epoch: epoch,
                welcomeAt: welcomeAt, requireChannel: requireChannel)
        }
    }

    private func persistWelcomeAnchor(in session: DatabaseSession, cidString: String, epoch: UInt64, welcomeAt: Date,
                                      requireChannel: Bool) throws {
        guard let cid = try? ChannelId(cid: cidString), let dto = session.channel(cid: cid) else {
            if requireChannel { throw ClientError.Unexpected("Channel is missing for prepared Welcome.") }
            return
        }
        dto.mlsGroupJoinedAt = welcomeAt.bridgeDate
        dto.mlsFirstDecryptableEpoch = NSNumber(value: epoch)
    }

    private func backfillFirstDecryptableEpochIfNeeded(
        cidString: String,
        verifiedEpoch: UInt64
    ) throws {
        guard verifiedEpoch <= UInt64(Int64.max) else {
            throw ClientError.Unexpected("Verified MLS join epoch exceeds local storage range.")
        }
        try database.writeAndWait { session in
            guard let cid = try? ChannelId(cid: cidString),
                  let dto = session.channel(cid: cid),
                  dto.mlsFirstDecryptableEpoch == nil else { return }
            dto.mlsFirstDecryptableEpoch = NSNumber(value: verifiedEpoch)
        }
    }
    
    func consumeKeyPackagesForEnable(
        in cid: ChannelId,
        targetUserIds: [String],
        requiredRecipientIds: [String]? = nil,
        projectId: String? = nil,
        completion: @escaping (Result<(keyPackages: [KeyPackage], welcomeTargetUserIds: [String]?, deferredExternalJoin: Bool, kpScopeKey: String, idempotencyKey: String), Error>) -> Void
    ) {
        let currentUserId = mlsClient.userId
        let selfSet = Set([currentUserId].compactMap { $0 })
        let isDirect = cid.type == .messaging
        let explicitRequiredRecipients = Set(requiredRecipientIds ?? targetUserIds).subtracting(selfSet)
        let resolvedProjectId = KeyPackageIdempotency.validUuidOrNil(projectId ?? cid.projectId)
        // B02-AND-06: Derive scope strictly from canonical transmitted targetUserIds (`[]` when omitted).
        let kpScopeKey = keyPackageIdempotency.buildScopeKey(
            userId: currentUserId,
            deviceId: mlsClient.currentDeviceId,
            projectId: resolvedProjectId,
            endpoint: "by_cid",
            purpose: .enableE2ee,
            cid: cid.rawValue,
            targets: targetUserIds
        )
        let idempotencyKey: String
        switch keyPackageIdempotency.acquireKey(scopeKey: kpScopeKey, cid: cid.rawValue) {
        case .key(let k):
            idempotencyKey = k
        case .replayUnavailable:
            completion(.failure(ClientError.Unexpected("key_package_idempotency_replay_unavailable")))
            return
        case .capacityExceeded:
            completion(.failure(ClientError.Unexpected("key_package_idempotency_capacity_exceeded")))
            return
        }
        apiClient.request(
            endpoint: .consumeKeyPackages(
                cid: cid,
                targetUserIds: targetUserIds,
                purpose: .enableE2ee,
                projectId: resolvedProjectId,
                idempotencyKey: idempotencyKey
            ),
            completion: { [weak self] result in
                switch result {
                case .success(let payload):
                    self?.keyPackageIdempotency.markCommitted(scopeKey: kpScopeKey, expectedKey: idempotencyKey)
                    let coveredRecipients = Set(payload.members.filter { !$0.keyPackages.isEmpty }.map(\.userId))
                    let outcomeRequiredRecipients = Set((payload.outcomes ?? []).map(\.userId)).subtracting(selfSet)
                    let requiredRecipients = explicitRequiredRecipients.union(outcomeRequiredRecipients)
                    let memberKeyPackages = payload.members.reduce(into: [[UInt8]]()) { acc, memberPackage in
                        acc.append(contentsOf: memberPackage.keyPackages.map(\.keyPackage))
                    }
                    if isDirect {
                        // Q4 = A: DM strictly requires every peer recipient to have at least one valid KeyPackage.
                        guard requiredRecipients.isSubset(of: coveredRecipients),
                              !memberKeyPackages.isEmpty || requiredRecipients.isEmpty else {
                            // B02-WTS-15: Retire UUIDv7 ONLY if zero KPs were consumed on server;
                            // retain within TTL when creator sibling KPs were returned/consumed.
                            if memberKeyPackages.isEmpty {
                                self?.keyPackageIdempotency.retireKey(scopeKey: kpScopeKey, expectedKey: idempotencyKey)
                            }
                            completion(.failure(ClientError.Unexpected("Recipient KeyPackage inventory is incomplete")))
                            return
                        }
                    }
                    // B02-AND-04: Never omit welcome_target_user_ids when Welcome is nonempty
                    // (including sibling-only Welcomes where coveredRecipients == {currentUserId}).
                    let welcomeTargets = KeyPackageIdempotency.resolveEnableWelcomeTargetUserIds(
                        coveredUserIds: coveredRecipients,
                        hasNonEmptyWelcome: !memberKeyPackages.isEmpty
                    )
                    let deferred = payload.deferredExternalJoin == true
                    do {
                        let keyPackages = try memberKeyPackages.map { bytes in
                            try KeyPackage.fromBytes(data: Data(bytes))
                        }
                        completion(.success((
                            keyPackages: keyPackages,
                            welcomeTargetUserIds: welcomeTargets,
                            deferredExternalJoin: deferred,
                            kpScopeKey: kpScopeKey,
                            idempotencyKey: idempotencyKey
                        )))
                    } catch {
                        completion(.failure(error))
                    }
                case .failure(let error):
                    self?.keyPackageIdempotency.recordError(
                        scopeKey: kpScopeKey,
                        expectedKey: idempotencyKey,
                        error: error,
                        consumedOnServer: false
                    )
                    log.error(
                        "[MLS] state=key_consume_failed \(PrivacySafeLogMetadata.errorFields(error))"
                    )
                    completion(.failure(error))
                }
            }
        )
    }

    func consumeKeyPackages(
        in cid: ChannelId,
        targetUserIds: [String],
        requiredRecipientIds: [String]? = nil,
        purpose: KeyPackageConsumePurpose? = nil,
        projectId: String? = nil,
        completion: @escaping (Result<[KeyPackage], Error>) -> Void
    ) {
        let currentUserId = mlsClient.userId
        let selfSet = Set([currentUserId].compactMap { $0 })
        let explicitRequiredRecipients = Set(requiredRecipientIds ?? targetUserIds).subtracting(selfSet)
        let resolvedProjectId = KeyPackageIdempotency.validUuidOrNil(projectId ?? cid.projectId)
        let idempotencyKey = KeyPackageIdempotency.generateUuidV7()
        apiClient.request(
            endpoint: .consumeKeyPackages(
                cid: cid,
                targetUserIds: targetUserIds,
                purpose: purpose,
                projectId: resolvedProjectId,
                idempotencyKey: idempotencyKey
            ),
            completion: { result in
                switch result {
                case .success(let payload):
                    let coveredRecipients = Set(payload.members.filter { !$0.keyPackages.isEmpty }.map(\.userId))
                    let outcomeRequiredRecipients = Set((payload.outcomes ?? []).map(\.userId)).subtracting(selfSet)
                    let requiredRecipients = explicitRequiredRecipients.union(outcomeRequiredRecipients)
                    guard requiredRecipients.isSubset(of: coveredRecipients) else {
                        completion(.failure(ClientError.Unexpected("Recipient KeyPackage inventory is incomplete")))
                        return
                    }
                    let memberKeyPackages = payload.members.reduce(into: [[UInt8]]()) { result, memberPackage in
                        let keyPackages = memberPackage.keyPackages.map({ $0.keyPackage})
                        result.append(contentsOf: keyPackages)
                    }
                    guard !memberKeyPackages.isEmpty || requiredRecipients.isEmpty else {
                        completion(.failure(ClientError.Unexpected("Recipient KeyPackage inventory is incomplete")))
                        return
                    }

                    do {
                        let keyPackages = try memberKeyPackages.map { bytes in
                            try KeyPackage.fromBytes(data: Data(bytes))
                        }
                        completion(.success(keyPackages))
                    } catch {
                        completion(.failure(error))
                    }
                case .failure(let error):
                    log.error(
                        "[MLS] state=key_consume_failed \(PrivacySafeLogMetadata.errorFields(error))"
                    )
                    completion(.failure(error))
                }
            }
        )
    }

    /// Consumes available KeyPackages for `targetUserIds` under Option B2 (uhm-021).
    /// Legacy 2-argument call preserves omitted `purpose` with a fresh RFC 9562 UUIDv7;
    /// migrated callers supply explicit `purpose`, optional `cid`/`parentCid`, and `projectId`
    /// routed through `keyPackageIdempotency`.
    func consumeKeyPackagesBatch(
        targetUserIds: [String],
        purpose: KeyPackageConsumePurpose? = nil,
        cid: String? = nil,
        parentCid: String? = nil,
        countPerDevice: Int? = nil,
        projectId: String? = nil,
        completion: @escaping (Result<[KeyPackage], Error>) -> Void
    ) {
        consumeKeyPackagesBatchTracked(
            targetUserIds: targetUserIds,
            purpose: purpose,
            cid: cid,
            parentCid: parentCid,
            countPerDevice: countPerDevice,
            projectId: projectId
        ) { result in
            completion(result.map(\.keyPackages))
        }
    }

    func consumeKeyPackagesBatchTracked(
        targetUserIds: [String],
        purpose: KeyPackageConsumePurpose?,
        cid: String? = nil,
        parentCid: String? = nil,
        countPerDevice: Int? = nil,
        projectId: String? = nil,
        excludedUserIds: Set<String> = [],
        completion: @escaping (Result<(keyPackages: [KeyPackage], coveredUserIds: Set<String>, kpScopeKey: String?, idempotencyKey: String), Error>) -> Void
    ) {
        let resolvedProjectId = KeyPackageIdempotency.validUuidOrNil(projectId)
        let kpScopeKey: String?
        let idempotencyKey: String
        if let purpose {
            let scope = keyPackageIdempotency.buildScopeKey(
                userId: mlsClient.userId,
                deviceId: mlsClient.currentDeviceId,
                projectId: resolvedProjectId,
                endpoint: "batch",
                purpose: purpose,
                cid: cid,
                parentCid: parentCid,
                countPerDevice: max(1, countPerDevice ?? 1),
                targets: targetUserIds
            )
            switch keyPackageIdempotency.acquireKey(scopeKey: scope, cid: cid) {
            case .key(let k):
                kpScopeKey = scope
                idempotencyKey = k
            case .replayUnavailable:
                completion(.failure(ClientError.Unexpected("key_package_idempotency_replay_unavailable")))
                return
            case .capacityExceeded:
                completion(.failure(ClientError.Unexpected("key_package_idempotency_capacity_exceeded")))
                return
            }
        } else {
            kpScopeKey = nil
            idempotencyKey = KeyPackageIdempotency.generateUuidV7()
        }

        apiClient.request(
            endpoint: .consumeKeyPackagesBatch(
                userIds: targetUserIds,
                purpose: purpose,
                cid: cid,
                parentCid: parentCid,
                countPerDevice: countPerDevice,
                projectId: resolvedProjectId,
                idempotencyKey: idempotencyKey
            ),
            completion: { [weak self] result in
                switch result {
                case .success(let payload):
                    if let kpScopeKey {
                        self?.keyPackageIdempotency.markCommitted(scopeKey: kpScopeKey, expectedKey: idempotencyKey)
                    }
                    let eligibleMembers = payload.members.filter { memberPackage in
                        !excludedUserIds.contains(memberPackage.userId)
                    }
                    let coveredUserIds = Set(
                        eligibleMembers
                            .filter { !$0.keyPackages.isEmpty }
                            .map(\.userId)
                    )
                    let memberKeyPackages = eligibleMembers.reduce(into: [[UInt8]]()) { acc, memberPackage in
                        acc.append(contentsOf: memberPackage.keyPackages.map(\.keyPackage))
                    }
                    do {
                        let keyPackages = try memberKeyPackages.map { bytes in
                            try KeyPackage.fromBytes(data: Data(bytes))
                        }
                        completion(.success((
                            keyPackages: keyPackages,
                            coveredUserIds: coveredUserIds,
                            kpScopeKey: kpScopeKey,
                            idempotencyKey: idempotencyKey
                        )))
                    } catch {
                        completion(.failure(error))
                    }
                case .failure(let error):
                    if let kpScopeKey {
                        self?.keyPackageIdempotency.recordError(
                            scopeKey: kpScopeKey,
                            expectedKey: idempotencyKey,
                            error: error,
                            consumedOnServer: false
                        )
                    }
                    log.error(
                        "[MLS] state=keypackage_consume_failed target_count=\(targetUserIds.count) "
                            + PrivacySafeLogMetadata.errorFields(error)
                    )
                    completion(.failure(error))
                }
            }
        )
    }

    func fetchAuthoritativeGroupInfo(
        cid: ChannelId,
        completion: @escaping (Result<GroupInfoPayload, Error>) -> Void
    ) {
        let groupInfoSpan = syncStartupTelemetry?.beginStartupPhase(.groupInfo)
        apiClient.request(endpoint: .getGroupInfo(cid: cid)) { result in
            groupInfoSpan?.end()
            completion(result)
        }
    }

    enum LocalBootstrapGroupState {
        case absent
        case established(epoch: UInt64, hasPendingCommit: Bool)
        case stagedEpoch0(groupId: Data, ratchetTree: Data, hasPendingCommit: Bool)
        case uncertainError(Error)
    }

    /// Strict serialized provider inspection before consuming KeyPackages or staging a bootstrap
    /// (`B02-IOS-02`). Distinguishes confirmed `.GroupNotFound` from existing groups (including
    /// established groups with pending membership commits!) and uncertain provider read failures.
    func inspectLocalGroupStateForBootstrap(cid: ChannelId) -> LocalBootstrapGroupState {
        do {
            return try performMlsMutation(cidString: cid.rawValue) {
                do {
                    let group = try self.mlsClient.loadGroup(with: cid.rawValue)
                    let epoch = group.epoch()
                    if epoch >= 1 {
                        return .established(epoch: epoch, hasPendingCommit: group.hasPendingCommit())
                    }
                    return .stagedEpoch0(
                        groupId: group.groupId(),
                        ratchetTree: group.exportRatchetTree().toBytes(),
                        hasPendingCommit: group.hasPendingCommit()
                    )
                } catch let error as MlsError {
                    if case .GroupNotFound = error {
                        return .absent
                    }
                    return .uncertainError(error)
                } catch {
                    return .uncertainError(error)
                }
            }
        } catch {
            return .uncertainError(error)
        }
    }

    /// Ownership- and exact-candidate-fenced cleanup for a definitively rejected transmission-#1 or
    /// proven losing epoch-1 bootstrap candidate (`B02-IOS-02`).
    /// Requires live `verifyOwnership()`, matching principal `(userId, deviceId)`, generation 0,
    /// epoch 0, exact `expectedGroupId`, AND exact `expectedRatchetTree` (binding to THIS
    /// candidate's unique random HPKE Leaf 0 public key) INSIDE `performMlsMutation`.
    @discardableResult
    func removeStagedCandidateIfMatches(
        cid: ChannelId,
        expectedGroupId: Data,
        expectedRatchetTree: Data,
        expectedUserId: String,
        expectedDeviceId: String,
        verifyOwnership: @escaping () -> Bool
    ) -> Bool {
        guard !expectedGroupId.isEmpty, !expectedRatchetTree.isEmpty else { return false }
        return (try? performMlsMutation(cidString: cid.rawValue) {
            guard verifyOwnership(),
                  self.mlsClient.userId == expectedUserId,
                  (self.mlsClient.currentDeviceId ?? "") == expectedDeviceId else {
                return false
            }
            do {
                let store = try self.mlsClient.membershipMutationStore()
                let hasIntent = store.hasIntent(cid: cid.rawValue)
                let hasRecord = (try store.load(cid: cid.rawValue)) != nil
                if hasIntent || hasRecord {
                    return false
                }
            } catch {
                return false
            }
            if let marker = self.mlsClient.loadGenerationMarker(cid: cid.rawValue),
               marker.generation > 0 {
                return false
            }
            let group: Group
            do {
                group = try self.mlsClient.loadGroup(with: cid.rawValue)
            } catch {
                return false
            }
            guard group.epoch() == 0,
                  group.groupId() == expectedGroupId,
                  group.exportRatchetTree().toBytes() == expectedRatchetTree else {
                return false
            }
            try? self.mlsClient.clearPendingCommit(in: cid)
            try self.mlsClient.deleteGroup(cid: cid.rawValue)
            return true
        }) ?? false
    }

    /// Ownership- and provider-fenced MLS bootstrap bundle preparation (`B02-IOS-02`):
    /// - Validates `verifyOwnership()`, absence of unresolved membership mutations, and strict
    ///   absence of ANY pre-existing group INSIDE `performMlsMutation` (never uses
    ///   `loadOrCreateGroup` and never deletes a pre-existing group!).
    /// - Rolls back ONLY the brand-new group created in this call if `addMember`/`selfUpdate` fails.
    func prepareBootstrapMlsBundle(
        for cid: ChannelId,
        memberKeypackages: [KeyPackage],
        expectedUserId: String,
        expectedDeviceId: String,
        verifyOwnership: @escaping () -> Bool
    ) throws -> (commitBundle: CommitBundle, ratchetTree: RatchetTree, groupInfo: Data, epoch: Int, groupId: Data, ratchetTreeBytes: Data) {
        try performMlsMutation(cidString: cid.rawValue) {
            guard verifyOwnership(),
                  self.mlsClient.userId == expectedUserId,
                  (self.mlsClient.currentDeviceId ?? "") == expectedDeviceId else {
                throw ClientError.Unexpected("mls_bootstrap_ownership_lost")
            }
            do {
                let store = try self.mlsClient.membershipMutationStore()
                let hasIntent = store.hasIntent(cid: cid.rawValue)
                let hasRecord = (try store.load(cid: cid.rawValue)) != nil
                if hasIntent || hasRecord {
                    throw ClientError.Unexpected("mls_pending_membership_mutation_exists")
                }
            } catch let error as ClientError {
                throw error
            } catch {
                throw ClientError.Unexpected("mls_membership_store_read_failed")
            }
            do {
                let existing = try self.mlsClient.loadGroup(with: cid.rawValue)
                throw ClientError.Unexpected("mls_existing_group_present epoch=\(existing.epoch())")
            } catch let error as MlsError {
                guard case .GroupNotFound = error else { throw error }
            }
            let group = try self.mlsClient.createGroup(with: cid.rawValue)
            do {
                let commitBundle: CommitBundle
                if memberKeypackages.isEmpty {
                    commitBundle = try self.mlsClient.selfUpdate(in: group)
                } else {
                    commitBundle = try self.mlsClient.addMember(
                        to: group,
                        memberKeyPackages: memberKeypackages
                    )
                }
                let ratchetTree = group.exportRatchetTree()
                let ratchetTreeBytes = ratchetTree.toBytes()
                guard let groupInfo = commitBundle.groupInfo, !groupInfo.isEmpty else {
                    throw ClientError("[MLS] create channel failed, no group info in commit bundle")
                }
                let epoch = Int(group.epoch())
                return (commitBundle, ratchetTree, groupInfo, epoch, group.groupId(), ratchetTreeBytes)
            } catch {
                // Roll back ONLY the brand-new group we just created above after proving absence.
                try? self.mlsClient.clearPendingCommit(in: cid)
                try? self.mlsClient.deleteGroup(cid: cid.rawValue)
                throw error
            }
        }
    }

    /// Legacy compatibility wrapper delegating to `prepareBootstrapMlsBundle` with strict non-overwrite.
    func createChannelMlsBundle(
        for cid: ChannelId,
        memberKeypackages: [KeyPackage]
    ) throws -> (CommitBundle, RatchetTree, Data, Int) {
        let prepared = try prepareBootstrapMlsBundle(
            for: cid,
            memberKeypackages: memberKeypackages,
            expectedUserId: mlsClient.userId ?? "",
            expectedDeviceId: mlsClient.currentDeviceId ?? "",
            verifyOwnership: { true }
        )
        return (prepared.commitBundle, prepared.ratchetTree, prepared.groupInfo, prepared.epoch)
    }
    
    func addMember(to cid: ChannelId, memberKeypackages: [KeyPackage]) throws -> (CommitBundle, RatchetTree, Data, Int) {
        try performMlsMutation(cidString: cid.rawValue) {
            let group = try self.mlsClient.loadOrCreateGroup(with: cid.rawValue)
            let commitBundle = try self.mlsClient.addMember(
                to: group,
                memberKeyPackages: memberKeypackages
            )

            let ratchetTree = group.exportRatchetTree()

            guard let groupInfo = commitBundle.groupInfo else {
                throw ClientError("[MLS] add member failed, no group info in commit bundle")
            }
            let epoch = Int(group.epoch())
            log.debug("TTTTTTTT ADD MEMBER CURRENT EPOCH: \(epoch)")
            return (commitBundle, ratchetTree, groupInfo, epoch)
        }
    }

    /// Adds new members while removing pending "ghost" leaves (members who self-left but
    /// whose MLS leaf has not been evicted yet) in a SINGLE composite commit.
    ///
    /// Self-leave does not remove the leaver's MLS leaf — only the designated evictor's
    /// `commit_eviction` does. Until that propagates, the leaf lingers, and a plain
    /// `add_members` fails when that same user is re-added (duplicate leaf) or when the
    /// roster still contains the ghost. Bundling the ghost removals into the add commit
    /// (the self-leave composite-cleanup flow) clears the stale leaves and adds the new
    /// members in one epoch advance.
    func addMembersWithRemovals(to cid: ChannelId, removeUserIds: [String], memberKeypackages: [KeyPackage]) throws -> (CommitBundle, RatchetTree, Data, Int) {
        try performMlsMutation(cidString: cid.rawValue) {
            let (commitBundle, ratchetTree, epoch) = try self.mlsClient.addMembersWithRemovals(
                in: cid.rawValue,
                removeUserIds: removeUserIds,
                addMembers: memberKeypackages
            )
            guard let groupInfo = commitBundle.groupInfo else {
                throw ClientError("[MLS] add member with removals failed, no group info in commit bundle")
            }
            log.debug(
                "[MLS] state=member_add_with_removals_created epoch=\(epoch) removal_count=\(removeUserIds.count)"
            )
            return (commitBundle, ratchetTree, groupInfo, epoch)
        }
    }

    func removeAllPendingChannel(cids: [String]) {
        
    }
    
    // MARK: - Pending Remove Member

    func prepareMembershipAdd(
        cid: ChannelId,
        targets: Set<String>,
        ghosts: [String],
        keyPackages: [KeyPackage],
        kpScopeKey: String? = nil,
        kpIdempotencyKey: String? = nil,
        noPending: Bool = false
    ) throws {
        try performMlsMutation(cidString: cid.rawValue) {
            let store = try self.mlsClient.membershipMutationStore()
            guard try store.load(cid: cid.rawValue) == nil else { throw ClientError.Unexpected("Resume staged membership mutation first") }
            let group = try self.mlsClient.loadGroup(with: cid.rawValue)
            try self.beginMembershipPreparation(store: store, cid: cid, action: "add", targets: targets, group: group)
            let bundle = try self.mlsClient.addMembersWithRemovals(in: cid.rawValue, removeUserIds: ghosts, addMembers: keyPackages)
            try self.membershipMutationStageHook("native_prepared")
            let record = MlsMembershipMutation(accountId: self.mlsClient.userId ?? "", cid: cid.rawValue, action: "add",
                targets: targets.sorted(), ghosts: ghosts.sorted(), groupId: group.groupId(), commit: bundle.0.commit,
                welcome: bundle.0.welcome ?? Data(), ratchetTree: bundle.1.toBytes(),
                groupInfo: try self.requireMembershipGroupInfo(bundle.0), epoch: bundle.2,
                kpScopeKey: kpScopeKey, kpIdempotencyKey: kpIdempotencyKey,
                noPending: noPending ? true : nil)
            try store.save(record)
            try store.finishIntent(cid: cid.rawValue)
            self.traceMembershipMutation(record, stage: "created")
        }
    }

    func hasAnyMemberLeaf(userIds: Set<String>, in cid: ChannelId) -> Bool {
        (try? performMlsMutation(cidString: cid.rawValue) {
            let group = try self.mlsClient.loadGroup(with: cid.rawValue)
            return userIds.contains { !group.membersByUserId(userId: $0).isEmpty }
        }) ?? true
    }

    func prepareMembershipRemove(cid: ChannelId, targets: Set<String>, ghosts: [String]) throws {
        try performMlsMutation(cidString: cid.rawValue) {
            let store = try self.mlsClient.membershipMutationStore()
            guard try store.load(cid: cid.rawValue) == nil else { throw ClientError.Unexpected("Resume staged membership mutation first") }
            let group = try self.mlsClient.loadGroup(with: cid.rawValue)
            try self.beginMembershipPreparation(store: store, cid: cid, action: "remove", targets: targets, group: group)
            let preparedGroup = try self.mlsClient.loadGroup(with: cid.rawValue)
            let bundle = try self.mlsClient.removeMembers(Array(targets.union(ghosts)), in: preparedGroup)
            try self.membershipMutationStageHook("native_prepared")
            let record = MlsMembershipMutation(accountId: self.mlsClient.userId ?? "", cid: cid.rawValue, action: "remove",
                targets: targets.sorted(), ghosts: ghosts.sorted(), groupId: group.groupId(), commit: bundle.commit,
                welcome: Data(), ratchetTree: Data(), groupInfo: try self.requireMembershipGroupInfo(bundle), epoch: Int(group.epoch()))
            try store.save(record)
            try store.finishIntent(cid: cid.rawValue)
            self.traceMembershipMutation(record, stage: "created")
        }
    }

    /// Q1 = A: Prepare an atomic inline MLS Remove Commit to attach to `ban_members`.
    func prepareMembershipBan(cid: ChannelId, targets: Set<String>, ghosts: [String]) throws {
        try performMlsMutation(cidString: cid.rawValue) {
            let store = try self.mlsClient.membershipMutationStore()
            guard try store.load(cid: cid.rawValue) == nil else { throw ClientError.Unexpected("Resume staged membership mutation first") }
            let group = try self.mlsClient.loadGroup(with: cid.rawValue)
            try self.beginMembershipPreparation(store: store, cid: cid, action: "ban", targets: targets, group: group)
            let preparedGroup = try self.mlsClient.loadGroup(with: cid.rawValue)
            let bundle = try self.mlsClient.removeMembers(Array(targets.union(ghosts)), in: preparedGroup)
            try self.membershipMutationStageHook("native_prepared")
            let record = MlsMembershipMutation(accountId: self.mlsClient.userId ?? "", cid: cid.rawValue, action: "ban",
                targets: targets.sorted(), ghosts: ghosts.sorted(), groupId: group.groupId(), commit: bundle.commit,
                welcome: Data(), ratchetTree: Data(), groupInfo: try self.requireMembershipGroupInfo(bundle), epoch: Int(group.epoch()))
            try store.save(record)
            try store.finishIntent(cid: cid.rawValue)
            self.traceMembershipMutation(record, stage: "created")
        }
    }

    private func beginMembershipPreparation(store: MlsMembershipMutationStore, cid: ChannelId, action: String,
                                            targets: Set<String>, group: Group) throws {
        guard store.hasIntent(cid: cid.rawValue) || !group.hasPendingCommit() else {
            throw ClientError.Unexpected("MLS mutation pending; reconcile server ACK first")
        }
        let resuming = try store.begin(cid: cid.rawValue, action: action, targets: targets)
        if resuming, group.hasPendingCommit() {
            // No complete artifact existed, so this candidate was never submitted.
            try self.mlsClient.clearPendingCommit(in: cid)
        }
    }

    private func requireMembershipGroupInfo(_ bundle: CommitBundle) throws -> Data {
        guard let info = bundle.groupInfo, !info.isEmpty else { throw ClientError.Unexpected("Membership GroupInfo missing") }
        return info
    }

    private func traceMembershipMutation(_ record: MlsMembershipMutation, stage: String) {
        let hash = SHA256.hash(data: record.commit).prefix(6).map { String(format: "%02x", $0) }.joined()
        log.info("mls_membership_trace stage=\(stage) action=\(record.action) epoch=\(record.epoch) commit_hash=\(hash)", subsystems: .mls)
    }

    /// Returns false only when this channel has no staged logical membership operation.
    @discardableResult
    func resumeMembershipMutation(cid: ChannelId, action: String? = nil, targets: Set<String>? = nil,
                                  completion: @escaping (Error?) -> Void) throws -> Bool {
        let record = try performMlsMutation(cidString: cid.rawValue) {
            try self.mlsClient.membershipMutationStore().load(cid: cid.rawValue)
        }
        guard let record else { return false }
        guard (action == nil || action == record.action), (targets == nil || targets == Set(record.targets)) else {
            completion(ClientError.Unexpected("Another membership operation is pending"))
            return true
        }
        if record.canRebase == true, action != nil, targets != nil {
            try performMlsMutation(cidString: cid.rawValue) {
                let store = try self.mlsClient.membershipMutationStore()
                guard let current = try store.load(cid: cid.rawValue), current.commit == record.commit,
                      current.canRebase == true else { throw ClientError.Unexpected("Membership recovery state changed") }
                _ = try store.begin(cid: cid.rawValue, action: record.action, targets: Set(record.targets))
                try store.remove(cid: cid.rawValue)
            }
            traceMembershipMutation(record, stage: "revalidate_after_epoch_stale")
            // ChannelUpdater now fetches a complete roster before creating the replacement.
            return false
        }
        if record.canRebase == true, action == nil, targets == nil {
            try performMlsMutation(cidString: cid.rawValue) {
                let store = try self.mlsClient.membershipMutationStore()
                guard let current = try store.load(cid: cid.rawValue), current.commit == record.commit,
                      current.canRebase == true else { return }
                try store.remove(cid: cid.rawValue)
                try? store.finishIntent(cid: cid.rawValue)
            }
            traceMembershipMutation(record, stage: "retired_superseded_after_sync")
            completion(nil)
            return false
        }
        if record.needsEpochSync == true {
            completion(ClientError.Unexpected("Membership mutation requires canonical epoch sync"))
            // Sync completion may observe this record; only an explicit retry requests another sync.
            if action != nil, membershipMutationSender == nil { performE2eChannelSync(cid: cid, telemetryTrigger: .sendBlocked) }
            return true
        }
        membershipRequestLock.lock()
        let inserted = membershipRequestsInFlight.insert(cid.rawValue).inserted
        membershipLastAttempt[cid.rawValue] = Date()
        membershipRequestLock.unlock()
        guard inserted else { completion(ClientError.Unexpected("Membership operation is already in flight")); return true }
        let settle: (Error?) -> Void = { [weak self] error in
            guard let self else { return }
            var result = error
            if let error, Self.isMembershipEpochStale(error) {
                do { try self.markMembershipEpochStale(cid: cid) } catch { result = error }
            } else if let error, record.action == "add", Self.isMembershipAlreadyExistsOrInvited(error) {
                try? self.abortRejectedMembershipMutation(cid: cid, expectedCommit: record.commit, stage: "aborted_already_exists_or_invited")
                if let kpScope = record.kpScopeKey, let kpKey = record.kpIdempotencyKey {
                    self.keyPackageIdempotency.retireKey(scopeKey: kpScope, expectedKey: kpKey)
                }
                // Only attribute the generic server error to a specific user when the batch had a
                // single target. For multi-user batches the backend error does not identify which
                // target conflicted, so leave `pendingUserIds` empty rather than misclassifying
                // un-invited targets.
                let attributedPending = record.targets.count == 1 ? record.targets : []
                result = ClientError.AddMembersAlreadyInvitedOrExisting(
                    pendingUserIds: attributedPending,
                    activeMemberUserIds: [],
                    underlyingError: error
                )
            } else if let error, Self.isDefiniteTerminalMembershipRejection(error, action: record.action) {
                try? self.abortRejectedMembershipMutation(cid: cid, expectedCommit: record.commit, stage: "aborted_terminal_rejection")
                if let kpScope = record.kpScopeKey, let kpKey = record.kpIdempotencyKey {
                    self.keyPackageIdempotency.fenceReplayUnavailable(scopeKey: kpScope, expectedKey: kpKey)
                }
            }
            if result == nil {
                do {
                    try self.performMlsMutation(cidString: cid.rawValue) {
                        guard self.mlsClient.userId == record.accountId else { throw ClientError.Unexpected("MLS account changed") }
                        let store = try self.mlsClient.membershipMutationStore()
                        if var current = try store.load(cid: cid.rawValue) {
                            guard current.commit == record.commit else { throw ClientError.Unexpected("MLS membership scope changed") }
                            current.acknowledged = true
                            try store.save(current)
                            self.traceMembershipMutation(current, stage: "ack")
                            try self.membershipMutationStageHook("acknowledged")
                            try self.finishAcceptedMembershipMutation(current)
                        }
                    }
                } catch { result = error }
            }
            self.membershipRequestLock.lock()
            self.membershipRequestsInFlight.remove(cid.rawValue)
            self.membershipRequestLock.unlock()
            let hash = SHA256.hash(data: record.commit).prefix(6).map { String(format: "%02x", $0) }.joined()
            let stillStaged = (try? self.mlsClient.membershipMutationStore().load(cid: cid.rawValue)) != nil
            let stage = result == nil ? "settled" : (stillStaged ? "retained" : "aborted")
            log.info("mls_membership_trace stage=\(stage) action=\(record.action) epoch=\(record.epoch) commit_hash=\(hash)", subsystems: .mls)
            completion(result)
            if result != nil, self.membershipMutationSender == nil { self.performE2eChannelSync(cid: cid, telemetryTrigger: .sendBlocked) }
        }
        if record.acknowledged { settle(nil); return true }
        if let sender = membershipMutationSender { sender(record, settle); return true }
        guard mlsClient.userId == record.accountId else { settle(ClientError.Unexpected("MLS account changed")); return true }
        let endpoint: Endpoint<EmptyResponse>
        let generation = groupGeneration(for: cid)
        let wireGroupId: Data? = generation > 0 ? record.groupId : nil
        if record.action == "add" {
            let body = AddMembersRequestBody(addMembers: record.targets, commit: record.commit, welcome: record.welcome,
                ratchetTree: record.ratchetTree, epoch: record.epoch, groupInfo: record.groupInfo,
                groupGeneration: generation, groupId: wireGroupId, noPending: record.noPending)
            endpoint = .addMembers(cid: cid, userIds: Set(record.targets), mlsBody: body, noPending: record.noPending == true)
        } else if record.action == "ban" {
            let body = BanMembersRequestBody(banMembers: record.targets, commit: record.commit,
                epoch: record.epoch, groupInfo: record.groupInfo,
                groupGeneration: generation, groupId: wireGroupId)
            endpoint = .banMember(record.targets, cid: cid, mlsBody: body)
        } else {
            let body = RemoveMembersRequestBody(removeMembers: record.targets, selfRemove: false,
                commit: record.commit, epoch: record.epoch, groupInfo: record.groupInfo,
                groupGeneration: generation, groupId: wireGroupId)
            endpoint = .removeMembers(cid: cid, userIds: Set(record.targets), mlsBody: body)
        }
        traceMembershipMutation(record, stage: "request")
        apiClient.request(endpoint: endpoint) { settle($0.error) }
        return true
    }

    static func isMembershipEpochStale(_ error: Error) -> Bool {
        let api = (error as? ErmisApiError) ?? ((error as? ClientError)?.underlyingError as? ErmisApiError)
        guard let api, [400, 409].contains(api.httpStatusCode) else { return false }
        if api.reason?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "epoch_stale" {
            return true
        }
        return api.message.lowercased().contains("epoch_stale:")
    }

    static func isMembershipAlreadyExistsOrInvited(_ error: Error) -> Bool {
        let api = (error as? ErmisApiError) ?? ((error as? ClientError)?.underlyingError as? ErmisApiError)
        guard let api else { return false }
        if api.type == .alreadyIsMember { return true }
        guard [400, 409].contains(api.httpStatusCode) else { return false }
        let normalized = api.message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.contains("member_already_exists_or_invited")
            || normalized.contains("already_a_member")
            || normalized.contains("already a member")
            || normalized.contains("already is a member")
            || normalized.contains("add_members must not be empty")
    }

    static func isDefiniteTerminalMembershipRejection(_ error: Error, action: String) -> Bool {
        let api = (error as? ErmisApiError) ?? ((error as? ClientError)?.underlyingError as? ErmisApiError)
        guard let api else { return false }
        let normalized = api.message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        // Never abort epoch_stale or transition-pending retries.
        if isMembershipEpochStale(error) || normalized.contains("mls_transition_pending") || normalized.contains("epoch_stale") {
            return false
        }
        if action == "add", isMembershipAlreadyExistsOrInvited(error) {
            return true
        }
        // Only HTTP 400 pre-commit validation errors are definite terminal rejections.
        // HTTP 403/401/408/429/5xx must always retain the staged artifact.
        guard api.httpStatusCode == 400 else { return false }
        let commonMarkers = [
            "channel not found",
            "you are not a member of this channel",
            "you are banned from this channel",
            "you don't have permision to",
            "you don't have permission to",
            "you have to accept invite first",
            "non-gated topic uses parent mls group",
            "mls generation, groupid, or epoch does not match",
        ]
        if commonMarkers.contains(where: { normalized.contains($0) }) { return true }
        if action == "remove" || action == "ban" {
            let removeMarkers = [
                "you can't remove member outside of this channel",
                "you can't remove owner",
                "you can't remove moder",
                "you can't remove members from a direct or general channel",
                "you can only leave this channel",
                "you can't remove member while leaving",
                "remove_members fields is empty",
                "self_remove can only be used when leaving yourself",
            ]
            if removeMarkers.contains(where: { normalized.contains($0) }) { return true }
        }
        return false
    }

    func clearMembershipMutationIntent(cid: ChannelId) {
        try? performMlsMutation(cidString: cid.rawValue) {
            let store = try self.mlsClient.membershipMutationStore()
            if (try store.load(cid: cid.rawValue)) == nil {
                try? store.finishIntent(cid: cid.rawValue)
            }
        }
    }

    func queuePendingRemoveMembers(userIds: Set<UserId>, in cid: ChannelId) {
        guard !userIds.isEmpty else { return }
        try? database.writeAndWait { session in
            for userId in userIds {
                session.savePendingRemoveMember(userId: userId, channelCid: cid.rawValue)
            }
        }
    }

    private func abortRejectedMembershipMutation(
        cid: ChannelId,
        expectedCommit: Data,
        stage: String = "aborted_already_exists_or_invited"
    ) throws {
        try performMlsMutation(cidString: cid.rawValue) {
            let store = try self.mlsClient.membershipMutationStore()
            guard let current = try store.load(cid: cid.rawValue),
                  !current.acknowledged,
                  current.commit == expectedCommit else { return }
            if let group = try? self.mlsClient.loadGroup(with: cid.rawValue), group.hasPendingCommit() {
                try self.mlsClient.clearPendingCommit(in: cid)
            }
            try store.remove(cid: cid.rawValue)
            try? store.finishIntent(cid: cid.rawValue)
            self.traceMembershipMutation(current, stage: stage)
        }
    }

    func markMembershipEpochStale(cid: ChannelId) throws {
        try performMlsMutation(cidString: cid.rawValue) {
            let store = try self.mlsClient.membershipMutationStore()
            guard var current = try store.load(cid: cid.rawValue), !current.acknowledged else { return }
            current.needsEpochSync = true
            try store.save(current)
            self.traceMembershipMutation(current, stage: "epoch_stale_sync_required")
        }
    }

    /// Called only for an envelope in the authoritative ordered protocol stream.
    /// Returns true for our own accepted candidate; other commits still require native apply.
    func reconcileMembershipProtocolBeforeApply(cid: ChannelId, epoch: Int, commit: Data) throws -> Bool {
        try performMlsMutation(cidString: cid.rawValue) {
            let store = try self.mlsClient.membershipMutationStore()
            let group = try self.mlsClient.loadGroup(with: cid.rawValue)
            guard var current = try store.load(cid: cid.rawValue), current.groupId == group.groupId(),
                  current.epoch + 1 == epoch else { return false }
            if current.commit == commit {
                current.acknowledged = true
                try store.save(current)
                try self.finishAcceptedMembershipMutation(current)
                return true
            }
            let hash = Data(SHA256.hash(data: commit))
            guard !current.acknowledged, current.supersededCommitHash == nil || current.supersededCommitHash == hash else {
                throw ClientError.Unexpected("Conflicting canonical membership proof")
            }
            current.needsEpochSync = true
            current.supersededCommitHash = hash
            try store.save(current)
            if group.hasPendingCommit() { try self.mlsClient.clearPendingCommit(in: cid) }
            self.traceMembershipMutation(current, stage: "competing_epoch")
            return false
        }
    }

    /// Preserve the original logical operation until its winning epoch is durable locally.
    func markMembershipCanonicalPersisted(cid: ChannelId, epoch: Int, commit: Data) throws {
        try performMlsMutation(cidString: cid.rawValue) {
            let store = try self.mlsClient.membershipMutationStore()
            guard var current = try store.load(cid: cid.rawValue), current.needsEpochSync == true,
                  current.epoch + 1 == epoch, current.supersededCommitHash == Data(SHA256.hash(data: commit)) else { return }
            let group = try self.mlsClient.loadGroup(with: cid.rawValue)
            guard group.groupId() == current.groupId, group.epoch() >= UInt64(epoch) else {
                throw ClientError.Unexpected("Canonical membership state not persisted")
            }
            current.canRebase = true
            try store.save(current)
        }
    }


    func persistCanonicalMembershipProtocol(cid: ChannelId, group: Group, epoch: Int, commit: Data,
                                            serverAcceptedAt: Date? = nil) throws -> MlsProcessedProtocolMessage {
        try performMlsMutation(cidString: cid.rawValue) {
            let processed: MlsProcessedProtocolMessage
            if let serverAcceptedAt {
                processed = try self.mlsClient.processProtocolMessage(data: commit, in: group, serverAcceptedAt: serverAcceptedAt)
            } else {
                processed = try self.mlsClient.processProtocolMessage(data: commit, in: group)
            }
            guard epoch > 0, case .commit(let metadata) = processed,
                  metadata.groupEpochAfter == UInt64(epoch), group.epoch() == UInt64(epoch) else {
                throw E2eeSyncApplyError.invalidCommit(reason: "Canonical membership commit did not reach target epoch")
            }
            try self.mlsClient.saveState(of: group)
            try self.markMembershipCanonicalPersisted(cid: cid, epoch: epoch, commit: commit)
            return processed
        }
    }

    private func finishAcceptedMembershipMutation(_ record: MlsMembershipMutation) throws {
        guard record.acknowledged, mlsClient.userId == record.accountId else { throw ClientError.Unexpected("Membership accepted proof missing") }
        let cid = try ChannelId(cid: record.cid)
        var group = try mlsClient.loadGroup(with: record.cid)
        guard group.groupId() == record.groupId else { throw ClientError.Unexpected("Membership group identity changed") }
        if group.hasPendingCommit() { try mlsClient.mergePendingCommit(in: cid) }
        group = try mlsClient.loadGroup(with: record.cid)
        guard Int(group.epoch()) == record.epoch + 1 else { throw ClientError.Unexpected("Membership epoch mismatch") }
        try mlsClient.saveState(of: group)
        try database.writeAndWait { session in
            for userId in record.ghosts where group.membersByUserId(userId: userId).isEmpty
                || (record.action == "add" && record.targets.contains(userId)) {
                session.deletePendingRemoveMember(userId: userId, channelCid: record.cid)
            }
        }
        try membershipMutationStageHook("merged")
        traceMembershipMutation(record, stage: "merged")
        try mlsClient.membershipMutationStore().remove(cid: record.cid)
        // B02-IOS-05: Retire the exact logical operation's KP idempotency key upon definitive
        // completion so subsequent remove+re-add within 60s issues a fresh UUIDv7!
        if let kpScope = record.kpScopeKey, let kpKey = record.kpIdempotencyKey {
            keyPackageIdempotency.retireKey(scopeKey: kpScope, expectedKey: kpKey)
        }
    }

    static func hasNewerActiveMembership(
        memberCreatedAt: Date?, isJoined: Bool, removedAt: Date
    ) -> Bool {
        isJoined && (memberCreatedAt ?? .distantPast) > removedAt
    }

    /// A delayed removal cannot delete a group or queue a ghost after a newer re-add.
    private func isObsoleteMemberRemoval(cid: ChannelId, userId: String, removedAt: Date) -> Bool {
        var newerActiveMembership = false
        e2eReadContext.performAndWait {
            let channel = ChannelDTO.load(cid: cid, context: e2eReadContext)
            newerActiveMembership = channel?.members.contains(where: { member in
                member.user.userId == userId && Self.hasNewerActiveMembership(
                    memberCreatedAt: member.memberCreatedAt?.bridgeDate,
                    isJoined: member.isJoined || member.channelRoleRaw == MemberRole.pending.rawValue,
                    removedAt: removedAt
                )
            }) == true
        }
        return newerActiveMembership
    }

    /// Returns all user IDs that have a pending self-remove in the given channel.
    /// Use this when adding or removing members to check if the channel has pending removals.
    func getPendingRemoveMemberUserIds(channelCid: String) -> [String] {
        var userIds: [String] = []
        database.viewContext.performAndWait {
            userIds = PendingRemoveMemberDTO.loadAll(channelCid: channelCid, context: database.viewContext).map(\.userId)
        }
        return userIds
    }

    /// Checks whether a specific member has a pending self-remove in the given channel.
    func hasPendingRemoveMember(userId: String, channelCid: String) -> Bool {
        var result = false
        database.viewContext.performAndWait {
            result = PendingRemoveMemberDTO.load(userId: userId, channelCid: channelCid, context: database.viewContext) != nil
        }
        return result
    }

    /// Removes a member from the pending remove list after it has been handled.
    func deletePendingRemoveMember(userId: String, channelCid: String) {
        database.write { session in
            session.deletePendingRemoveMember(userId: userId, channelCid: channelCid)
        }
    }

    /// Removes multiple members from the pending remove list after they have been handled.
    func deletePendingRemoveMembers(userIds: [String], channelCid: String) {
        database.write { session in
            session.deletePendingRemoveMembers(userIds: userIds, channelCid: channelCid)
        }
    }

    // No product entry point currently exposes manual drain-only eviction.
    // Pending ghosts are resolved by the next verified composite add/remove.

    func removeMembers(_ userIds: [String], in cid: ChannelId) throws -> (CommitBundle, Data, Int) {
        try performMlsMutation(cidString: cid.rawValue) {
            let group = try self.mlsClient.loadGroup(with: cid.rawValue)
            let commitBundle = try self.mlsClient.removeMembers(userIds, in: group)
            guard let groupInfo = commitBundle.groupInfo else {
                throw ClientError("[MLS] Remove member failed, no group info in commit bundle")
            }
            let epoch = Int(group.epoch())
            log.debug("TTTTTTTT REMOVE MEMBER CURRENT EPOCH: \(epoch)")
            return (commitBundle, groupInfo, epoch)
        }
    }
    
    private var groupInfoRepairScope: GroupInfoRepairScope? {
        guard let accountId = mlsClient.userId, let deviceId = mlsClient.currentDeviceId else { return nil }
        return .init(accountId: accountId, deviceId: deviceId)
    }

    private struct GiPublicationJob: Codable {
        let identity: String
        let body: Data
        var attempts: Int
        var dueAt: Date
        var finished: Bool
    }
    private let giPublicationLock = NSLock()
    private var giPublicationsInFlight = Set<String>()
    private var giDiscoveryLastAt = Date.distantPast

    private func giPublicationKey(cid: String, scope: GroupInfoRepairScope) -> String {
        let owner = Data("\(scope.accountId):\(scope.deviceId):\(cid)".utf8)
        return "ermis_gi_publication_v1:" + SHA256.hash(data: owner).map { String(format: "%02x", $0) }.joined()
    }

    private func handleGroupInfoRefreshRequested(_ event: GroupInfoRefreshRequestedEvent) {
        reconcileGiPublication(cid: event.cid)
    }

    private func handleGroupInfoUploaded(_ event: GroupInfoUploadedEvent) {
        // Availability hints never activate MLS state or grant Ready.
    }

    private struct GiDiscoveryBody: Encodable { let protocol_version = 1; let cids: [String] }
    private struct GiDiscoveryResponse: Decodable {
        struct Item: Decodable { let result: String; let publication_marker: GiPublicationMarker? }
        let states: [String: Item]
    }

    private func reconcilePendingGroupInfoRepairs() {
        guard mlsRolloutControls.groupInfoRepairEnabled, let scope = groupInfoRepairScope else { return }
        giPublicationLock.lock()
        guard Date().timeIntervalSince(giDiscoveryLastAt) >= 30 else { giPublicationLock.unlock(); return }
        giDiscoveryLastAt = Date()
        giPublicationLock.unlock()
        // One bounded batch per page replaces all-group claim/lease scans.
        let cids = (try? mlsClient.getStoredGroupIdList()) ?? []
        for offset in stride(from: 0, to: cids.count, by: 20) {
            let body = GiDiscoveryBody(cids: Array(cids[offset..<min(offset + 20, cids.count)]))
            let endpoint = Endpoint<GiDiscoveryResponse>(path: .mlsControl("v1/e2ee/mls/recovery/discover"), method: .post, body: body, needDeviceId: true)
            apiClient.request(endpoint: endpoint) { [weak self] result in
                guard let self, self.groupInfoRepairScope == scope, case .success(let response) = result else { return }
                for (raw, item) in response.states where item.result == "state" {
                    guard let marker = item.publication_marker, let cid = try? ChannelId(cid: raw) else { continue }
                    self.publishGi(cid: cid, marker: marker, scope: scope)
                }
            }
        }
    }

    private func reconcileGiPublication(cid: ChannelId) {
        guard mlsRolloutControls.groupInfoRepairEnabled, let scope = groupInfoRepairScope else { return }
        apiClient.request(endpoint: .getGroupInfoRefresh(cid: cid)) { [weak self] result in
            guard let self, self.groupInfoRepairScope == scope,
                case .success(let response) = result, let marker = response.marker else { return }
            self.publishGi(cid: cid, marker: marker, scope: scope)
        }
    }

    private func publishGi(cid: ChannelId, marker: GiPublicationMarker, scope: GroupInfoRepairScope) {
        let identityOwner = mlsClient.identity
        let key = giPublicationKey(cid: cid.rawValue, scope: scope)
        giPublicationLock.lock()
        guard giPublicationsInFlight.insert(key).inserted else { giPublicationLock.unlock(); return }
        giPublicationLock.unlock()
        let finish: () -> Void = { [weak self] in
            guard let self else { return }
            self.giPublicationLock.lock(); self.giPublicationsInFlight.remove(key); self.giPublicationLock.unlock()
        }
        do {
            let target = mlsClient.loadGenerationMarker(cid: cid.rawValue)
            let body: UploadGroupInfoRequestBody = try performMlsMutation(cidString: cid.rawValue) {
                guard self.groupInfoRepairScope == scope, self.mlsClient.identity === identityOwner, self.mlsClient.loadPendingGenerationJoin(cid: cid.rawValue) == nil,
                    self.loadMlsRebootstrapCheckpoint(cid: cid.rawValue) == nil,
                    (target?.generation ?? 0) == marker.group_generation else { throw ClientError("GI publication owner changed") }
                let group = try self.mlsClient.loadGroup(with: cid.rawValue)
                guard group.isOperational(), !group.hasPendingCommit(), group.epoch() == marker.epoch else { throw ClientError("GI publication epoch changed") }
                let gi = try self.mlsClient.exportGroupInfo(of: group)
                guard !gi.isEmpty, gi.count <= 1_048_576 else { throw ClientError("Invalid GroupInfo size") }
                return UploadGroupInfoRequestBody(groupInfo: gi, epoch: Int(marker.epoch),
                    expected: GiPublicationTarget(groupGeneration: marker.group_generation, groupId: target?.groupId?.base64EncodedString()),
                    observedHash: marker.observed_hash)
            }
            guard let signer = identityOwner?.signaturePublicKey() else { finish(); return }
            let signerHash = SHA256.hash(data: signer).map { String(format: "%02x", $0) }.joined()
            let identity = "\(signerHash):\(marker.group_generation):\(marker.epoch):\(target?.groupId?.base64EncodedString() ?? ""):\(marker.observed_hash ?? "")"
            let stored = try mlsClient.readRecoveryCheckpoint(key: key)
            var job = try stored.map { try JSONDecoder().decode(GiPublicationJob.self, from: $0) }
            if job?.identity != identity { job = GiPublicationJob(identity: identity, body: try JSONEncoder.ermis.encode(body), attempts: 0, dueAt: .distantPast, finished: false) }
            guard var reserved = job, !reserved.finished, reserved.attempts < 3, reserved.dueAt <= Date() else { finish(); return }
            reserved.attempts += 1
            reserved.dueAt = Date().addingTimeInterval(pow(2, Double(reserved.attempts)))
            let saved = try JSONEncoder().encode(reserved)
            try mlsClient.writeRecoveryCheckpoint(saved, key: key)
            guard try mlsClient.readRecoveryCheckpoint(key: key) == saved, groupInfoRepairScope == scope,
                mlsClient.loadGenerationMarker(cid: cid.rawValue) == target else { finish(); return }
            let endpoint = Endpoint<ChannelPayload>(path: .uploadGroupInfo(cid), method: .post, body: reserved.body, needDeviceId: true)
            apiClient.request(endpoint: endpoint) { [weak self] result in
                defer { finish() }
                guard let self, self.groupInfoRepairScope == scope, self.mlsClient.identity === identityOwner,
                    self.mlsClient.loadGenerationMarker(cid: cid.rawValue) == target,
                    (try? self.mlsClient.readRecoveryCheckpoint(key: key)) == saved else { return }
                if case .success = result {
                    var settled = reserved; settled.finished = true
                    if let data = try? JSONEncoder().encode(settled) { try? self.mlsClient.writeRecoveryCheckpoint(data, key: key) }
                }
            }
        } catch { finish() }
    }

    private func reportGroupInfoFailure(cid: ChannelId, groupInfo: GroupInfoPayload, reason: String) {
        guard mlsRolloutControls.groupInfoRepairEnabled else { return }
        let body = ReportGroupInfoFailureRequestBody(
            reason: reason,
            observedEpoch: groupInfo.epoch,
            observedHash: groupInfo.hash
        )
        apiClient.request(endpoint: .reportGroupInfoFailure(cid: cid, body: body)) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.reconcileGiPublication(cid: cid)
                self.groupInfoRepairCoordinator.emitRetryable(cid: cid.rawValue, delay: nil)
            case .failure(let error):
                if GroupInfoRepairCoordinator.shouldClearAfterServerFailure(error),
                   let scope = self.groupInfoRepairScope {
                    self.groupInfoRepairCoordinator.clearRemoved(scope: scope, cid: cid.rawValue)
                } else {
                    self.groupInfoRepairCoordinator.emitRetryable(cid: cid.rawValue, delay: nil)
                }
            }
        }
    }

    /// Joins a channel's MLS group from its server-published `group_info` via an external
    /// commit. Used when there is no usable Welcome (multi-device, invite-accept, or a
    /// Welcome that failed with `NoMatchingKeyPackage`).
    ///
    /// - Parameter retriesRemaining: When the server returns `group_info` flagged
    ///   `is_stale` (an active member hasn't published a fresh `group_info` for the current
    ///   epoch yet), we cannot external-join against it. We retry with backoff up to this
    ///   many times — the join succeeds once a member uploads fresh `group_info` (e.g. on
    ///   their next commit). This is the client half; the backend must actually refresh
    ///   `group_info` after epoch changes for the retries to converge.
    func externalJoinChannel(
        cid: ChannelId,
        retriesRemaining: Int = 3,
        requiresActiveMemberRecovery: Bool = false,
        replaceRetainedGroup: Bool = false,
        completion: @escaping (Error?) -> Void
    ) {
        let assertOwner = captureHistorySessionOwner()
        let identity = mlsClient.identity
        let finalize: (Error?) -> Void = { [weak self] error in
            if let self, let error {
                let alreadyAccounted = error is ExternalJoinResyncCooldownError
                    || error is ExternalJoinResyncBudgetExhaustedError
                    || error is ExternalJoinHeadConflict
                let hasPendingCandidate = self.mlsClient.loadPendingGenerationJoin(cid: cid.rawValue)?.externalJoinBody != nil
                if replaceRetainedGroup && !alreadyAccounted && !hasPendingCandidate {
                    let recorded = self.resyncCoordinator.recordFailure(
                        cid: cid.rawValue,
                        isResync: true,
                        removedOwnLeafIndex: self.resyncCoordinator.state(for: cid.rawValue).lastRemovedOwnLeafIndex,
                        endpoint: "single"
                    )
                    if recorded.isDegradedNeedsUserRetry {
                        self.setReadiness(.degradedNeedsUserRetry, for: cid.rawValue)
                    }
                } else if self.resyncCoordinator.isDegradedNeedsUserRetry(cid: cid.rawValue) {
                    self.setReadiness(.degradedNeedsUserRetry, for: cid.rawValue)
                }
            }
            completion(error)
        }
        attemptExternalJoin(cid: cid, retriesRemaining: retriesRemaining,
                            requiresActiveMemberRecovery: requiresActiveMemberRecovery,
                            replaceRetainedGroup: replaceRetainedGroup) { [weak self] error in
            guard let self, let head = error as? ExternalJoinHeadConflict else {
                finalize(error)
                return
            }
            if self.resyncCoordinator.isDegradedNeedsUserRetry(cid: cid.rawValue) {
                self.setReadiness(.degradedNeedsUserRetry, for: cid.rawValue)
                finalize(ExternalJoinResyncBudgetExhaustedError(
                    cid: cid.rawValue,
                    attemptCount: self.resyncCoordinator.state(for: cid.rawValue).attemptCount,
                    maxAttempts: MlsExternalCommitResyncCoordinator.maxResyncAttempts
                ))
                return
            }
            let scope = cid.rawValue
            let retry = ExternalJoinRefresh(head: head, assertOwner: { [weak self] in
                try assertOwner()
                guard let self, self.mlsClient.identity === identity,
                      self.observedScopeMembership(scope) == true else {
                    throw ClientError.Unexpected("External join refresh lost its membership or owner.")
                }
            })
            // The refresh uses the same admission path and the original completion. A second
            // head conflict cannot re-enter this wrapper or reserve another successor.
            self.attemptExternalJoin(cid: cid, retriesRemaining: 0,
                                     requiresActiveMemberRecovery: requiresActiveMemberRecovery,
                                     replaceRetainedGroup: replaceRetainedGroup, refresh: retry,
                                     completion: finalize)
        }
    }

    private struct ExternalJoinHeadConflict: Error {
        let generation: UInt64
        let attemptedEpoch: UInt64
        let groupId: Data?
    }

    private struct ExternalJoinRefresh {
        let head: ExternalJoinHeadConflict
        let assertOwner: () throws -> Void
    }

    private func requireFreshExternalJoinOwner(_ cid: String, refresh: ExternalJoinRefresh) throws {
        try refresh.assertOwner()
        guard let accountId = mlsClient.userId,
              mlsClient.loadPendingGenerationJoin(cid: cid) == nil,
              try durableInboxStore.localJoinReceiptProof(accountId: accountId, scopeCid: cid) == nil else {
            throw ClientError.Unexpected("Another external join owns the scope.")
        }
    }

    private func attemptExternalJoin(
        cid: ChannelId,
        retriesRemaining: Int,
        requiresActiveMemberRecovery: Bool,
        replaceRetainedGroup: Bool,
        refresh: ExternalJoinRefresh? = nil,
        completion: @escaping (Error?) -> Void
    ) {
        let trace = E2eeJoinTrace.Context(cid: cid.rawValue)
        trace.info(
            stage: "external_join_started",
            source: "external_join",
            receipt: joinReceiptTraceStatus(for: cid.rawValue),
            groupLoaded: mlsClient.isGroupLoaded(cid: cid.rawValue),
            retriesRemaining: retriesRemaining
        )
        if let refresh {
            do {
                let welcomeInstalled = try performMlsMutation(cidString: cid.rawValue) {
                    try self.requireFreshExternalJoinOwner(cid.rawValue, refresh: refresh)
                    return !replaceRetainedGroup && self.mlsClient.isGroupLoaded(cid: cid.rawValue)
                        && !self.mlsClient.hasNonOperationalGroup(cid: cid.rawValue)
                }
                if welcomeInstalled { completion(nil); return }
            } catch { completion(error); return }
            trace.info(stage: "external_join_retry_scheduled", source: "external_join",
                       reason: "head_conflict", localEpoch: refresh.head.attemptedEpoch)
        } else if (!replaceRetainedGroup
            || hasLocalJoinReceipt(for: cid.rawValue)
            || mlsClient.loadPendingGenerationJoin(cid: cid.rawValue)?.externalJoinBody != nil),
           recoverExternalJoinIfNeeded(
               cid: cid,
               replaceRetainedGroup: replaceRetainedGroup,
               completion: completion
           ) {
            trace.info(
                stage: "external_join_recovery_selected",
                source: "recovery",
                receipt: joinReceiptTraceStatus(for: cid.rawValue),
                groupLoaded: mlsClient.isGroupLoaded(cid: cid.rawValue),
                retriesRemaining: retriesRemaining
            )
            return
        }
        // B09 / B09-PARITY-06: Enforce local per-channel resync cooldown and retry budget BEFORE
        // fetching GroupInfo for ANY fresh resync attempt — including head-conflict refreshes —
        // as well as any channel with an active cooldown / degraded gate.
        // Lost-response recovery above has already bypassed this gate cleanly.
        if replaceRetainedGroup || resyncCoordinator.hasActiveRestriction(cid: cid.rawValue) {
            switch resyncCoordinator.preflight(cid: cid.rawValue, endpoint: "single", isLostResponseRecovery: false) {
            case .allowed:
                break
            case .degradedNeedsUserRetry(let attempts):
                setReadiness(.degradedNeedsUserRetry, for: cid.rawValue)
                completion(ExternalJoinResyncBudgetExhaustedError(
                    cid: cid.rawValue,
                    attemptCount: attempts,
                    maxAttempts: MlsExternalCommitResyncCoordinator.maxResyncAttempts
                ))
                return
            case .cooldownActive(let remainingSeconds, let attempts):
                completion(ExternalJoinResyncCooldownError(
                    cid: cid.rawValue,
                    retryAfterSeconds: remainingSeconds,
                    attemptCount: attempts,
                    isDegradedNeedsUserRetry: false,
                    source: "local_cooldown"
                ))
                return
            }
        }
        trace.info(
            stage: "group_info_requested",
            source: "external_join",
            receipt: joinReceiptTraceStatus(for: cid.rawValue),
            groupLoaded: mlsClient.isGroupLoaded(cid: cid.rawValue),
            retriesRemaining: retriesRemaining
        )
        let groupInfoSpan = syncStartupTelemetry?.beginStartupPhase(.groupInfo)
        apiClient.request(endpoint: .getGroupInfo(cid: cid)) { [weak self] (result: Result<GroupInfoPayload, Error>) in
            groupInfoSpan?.end()
            guard let self else {
                return
            }
            if let refresh {
                do {
                    let welcomeInstalled = try self.performMlsMutation(cidString: cid.rawValue) {
                        try self.requireFreshExternalJoinOwner(cid.rawValue, refresh: refresh)
                        return !replaceRetainedGroup && self.mlsClient.isGroupLoaded(cid: cid.rawValue)
                            && !self.mlsClient.hasNonOperationalGroup(cid: cid.rawValue)
                    }
                    if welcomeInstalled { completion(nil); return }
                } catch { completion(error); return }
            }
            switch result {
            case .success(let groupInfo):
                guard groupInfo.isValidExternalJoinIdentity(installedGeneration: self.groupGeneration(for: cid)) else {
                    completion(ClientError("Invalid external join generation identity."))
                    return
                }
                if let refresh {
                    let groupId = groupInfo.groupId.map { Data($0) }
                    guard !groupInfo.isStale,
                          UInt64(groupInfo.groupGeneration) == refresh.head.generation,
                          UInt64(groupInfo.epoch) >= refresh.head.attemptedEpoch,
                          groupId == refresh.head.groupId
                            || (refresh.head.generation == 0 && groupId == Data(cid.rawValue.utf8)) else {
                        completion(ClientError.Unexpected("External join refresh did not advance the rejected group head."))
                        return
                    }
                }
                trace.info(
                    stage: "group_info_received",
                    source: "external_join",
                    result: groupInfo.isStale ? "stale" : "fresh",
                    receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                    groupLoaded: self.mlsClient.isGroupLoaded(cid: cid.rawValue),
                    retriesRemaining: retriesRemaining
                )
                guard !groupInfo.isStale else {
                    guard self.mlsRolloutControls.groupInfoRepairEnabled else {
                        completion(ClientError("Group info is stale and GroupInfo repair is disabled."))
                        return
                    }
                    self.reportGroupInfoFailure(cid: cid, groupInfo: groupInfo, reason: "group_info_stale")
                    guard retriesRemaining > 0 else {
                        trace.info(
                            stage: "external_join_failed",
                            source: "external_join",
                            result: "failed",
                            reason: "group_info_stale",
                            receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                            groupLoaded: self.mlsClient.isGroupLoaded(cid: cid.rawValue),
                            retriesRemaining: 0
                        )
                        log.error(
                            "[E2E] state=external_join_failed reason=group_info_stale retries_remaining=0",
                            subsystems: .mls
                        )
                        completion(ClientError("Group info is stale; no fresh group_info available yet."))
                        return
                    }
                    let retryAttempt = max(0, 3 - retriesRemaining)
                    guard let delaySeconds = self.groupInfoRepairCoordinator.retryDelay(attempt: retryAttempt) else {
                        completion(ClientError("Group info is stale; refresh retry budget exhausted."))
                        return
                    }
                    trace.info(
                        stage: "external_join_retry_scheduled",
                        source: "external_join",
                        result: "retry",
                        reason: "group_info_stale",
                        receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                        groupLoaded: self.mlsClient.isGroupLoaded(cid: cid.rawValue),
                        retriesRemaining: retriesRemaining,
                        delaySeconds: Int(delaySeconds)
                    )
                    log.debug(
                        "[E2E] state=external_join_retry reason=group_info_stale delay_seconds=\(Int(delaySeconds)) retries_remaining=\(retriesRemaining)",
                        subsystems: .mls
                    )
                    DispatchQueue.global().asyncAfter(deadline: .now() + delaySeconds) { [weak self] in
                        self?.attemptExternalJoin(cid: cid, retriesRemaining: retriesRemaining - 1, requiresActiveMemberRecovery: requiresActiveMemberRecovery, replaceRetainedGroup: replaceRetainedGroup, completion: completion)
                    }
                    return
                }
                if requiresActiveMemberRecovery,
                   !groupInfo.authorizesActiveMemberRecovery {
                    completion(ClientError("External join requires an active member recovery prerequisite."))
                    return
                }
                do {
                    let externalJoinSpan = self.syncStartupTelemetry?.beginStartupPhase(.externalJoin)
                    // Re-check inside the mutation executor: a queued Welcome may have created
                    // the group while the group_info request was in flight.
                    let externalJoinResult: ExternalJoinResult?
                    do {
                        externalJoinResult = try performMlsMutation(cidString: cid.rawValue) {
                            let groupId = groupInfo.groupId.map { Data($0) }
                                ?? (refresh == nil ? nil : Data(cid.rawValue.utf8))
                            let targetEpoch = refresh.map { _ in UInt64(groupInfo.epoch) + 1 }
                            if let refresh { try self.requireFreshExternalJoinOwner(cid.rawValue, refresh: refresh) }
                            if replaceRetainedGroup {
                                guard requiresActiveMemberRecovery,
                                      let retained = try? self.mlsClient.loadGroup(with: cid.rawValue),
                                      (self.hasRetainedReplayBlock(cid.rawValue)
                                          && retained.epoch() < UInt64(groupInfo.epoch))
                                        || (self.mlsClient.hasNonOperationalGroup(cid: cid.rawValue)
                                            && retained.epoch() <= UInt64(groupInfo.epoch)) else {
                                    throw ClientError.Unexpected("Retained recovery is not authorized.")
                                }
                            } else if self.mlsClient.isGroupLoaded(cid: cid.rawValue) {
                                return nil
                            }
                            if let targetEpoch {
                                return try self.mlsClient.externalJoinIsolated(cid: cid.rawValue,
                                    generation: UInt64(groupInfo.groupGeneration), groupInfo: groupInfo.groupInfo.data,
                                    expectedGroupId: groupId, expectedTargetEpoch: targetEpoch)
                            }
                            return try self.mlsClient.externalJoinIsolated(cid: cid.rawValue,
                                generation: UInt64(groupInfo.groupGeneration), groupInfo: groupInfo.groupInfo.data,
                                expectedGroupId: groupId)
                        }
                    } catch {
                        externalJoinSpan?.end()
                        throw error
                    }
                    guard let externalJoinResult else {
                        externalJoinSpan?.end()
                        trace.info(
                            stage: "external_join_finished",
                            source: "external_join",
                            result: "welcome_won_race",
                            receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                            groupLoaded: true,
                            retriesRemaining: retriesRemaining
                        )
                        completion(nil)
                        return
                    }
                    log.debug(
                        "[E2E] state=external_join_group_created epoch=\(externalJoinResult.group.epoch()) is_resync=\(externalJoinResult.isResync)",
                        subsystems: .mls
                    )
                    if externalJoinResult.isResync || replaceRetainedGroup {
                        self.resyncCoordinator.recordResyncStarted(
                            cid: cid.rawValue,
                            isResync: externalJoinResult.isResync,
                            removedOwnLeafIndex: externalJoinResult.removedOwnLeafIndex,
                            endpoint: "single"
                        )
                    }
                    trace.info(
                        stage: "external_join_group_created",
                        source: "external_join",
                        result: "pending_commit_created",
                        receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                        groupLoaded: true,
                        localEpoch: externalJoinResult.group.epoch(),
                        retriesRemaining: retriesRemaining
                    )
                    requestExternalJoin(
                        to: cid,
                        externalJoinResult: externalJoinResult,
                        groupGeneration: groupInfo.groupGeneration,
                        groupId: groupInfo.groupId.map { Data($0) },
                        freshlyPrepared: true,
                        replaceRetainedGroup: replaceRetainedGroup,
                        externalJoinSpan: externalJoinSpan,
                        completion: completion
                    )
                } catch (let error) {
                    // External Join stages into an isolated provider. A loaded live group
                    // belongs to an independently accepted Welcome/recovery and must survive
                    // a candidate/discovery failure, including a Welcome queued at this boundary.
                    guard refresh == nil, self.mlsRolloutControls.groupInfoRepairEnabled else {
                        completion(error)
                        return
                    }
                    self.reportGroupInfoFailure(cid: cid, groupInfo: groupInfo, reason: "group_info_invalid")
                    trace.failure(
                        stage: "external_join_group_info_failed",
                        source: "external_join",
                        error: error,
                        receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                        groupLoaded: self.mlsClient.isGroupLoaded(cid: cid.rawValue)
                    )
                    log.error(
                        "[E2E] state=external_join_group_info_failed "
                            + PrivacySafeLogMetadata.errorFields(error),
                        subsystems: .mls
                    )
                    let retryAttempt = max(0, 3 - retriesRemaining)
                    if retriesRemaining > 0,
                       let delaySeconds = self.groupInfoRepairCoordinator.retryDelay(attempt: retryAttempt) {
                        self.groupInfoRepairCoordinator.emitRetryable(cid: cid.rawValue, delay: delaySeconds)
                        DispatchQueue.global().asyncAfter(deadline: .now() + delaySeconds) { [weak self] in
                            self?.attemptExternalJoin(
                                cid: cid,
                                retriesRemaining: retriesRemaining - 1,
                                requiresActiveMemberRecovery: requiresActiveMemberRecovery,
                                replaceRetainedGroup: replaceRetainedGroup,
                                completion: completion
                            )
                        }
                    } else {
                        completion(error)
                    }
                    return
                }
            case .failure(let error):
                trace.failure(
                    stage: "group_info_request_failed",
                    source: "external_join",
                    error: error,
                    receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                    groupLoaded: self.mlsClient.isGroupLoaded(cid: cid.rawValue)
                )
                completion(error)
            }
        }
    }

    /// Recovers the durable external-join boundary before issuing another mutation.
    /// Returns `true` when the call completed (or is completing) without a fresh request.
    private func recoverExternalJoinIfNeeded(
        cid: ChannelId,
        replaceRetainedGroup: Bool = false,
        completion: @escaping (Error?) -> Void
    ) -> Bool {
        let trace = E2eeJoinTrace.Context(cid: cid.rawValue)
        guard let accountId = mlsClient.userId else { return false }
        let proof: E2eeDurableInboxStore.LocalJoinReceiptProof?
        do {
            proof = try durableInboxStore.localJoinReceiptProof(
                accountId: accountId,
                scopeCid: cid.rawValue
            )
        } catch {
            trace.failure(
                stage: "join_receipt_read_failed",
                source: "recovery",
                error: error,
                receipt: "unavailable",
                groupLoaded: mlsClient.isGroupLoaded(cid: cid.rawValue)
            )
            completion(error)
            return true
        }

        if let marker = mlsClient.loadPendingGenerationJoin(cid: cid.rawValue), marker.externalJoinBody != nil {
            do {
                guard let candidate = try performMlsMutation(cidString: cid.rawValue, { try self.mlsClient.resumeExternalJoinCandidate(cid: cid.rawValue) }) else {
                    throw ClientError.Unexpected("External join checkpoint unavailable")
                }
                requestExternalJoin(
                    to: cid,
                    externalJoinResult: candidate,
                    groupGeneration: Int(marker.generation),
                    groupId: marker.groupId,
                    freshlyPrepared: false,
                    replaceRetainedGroup: replaceRetainedGroup || (marker.isResync == true),
                    completion: completion
                )
            } catch { completion(error) }
            return true
        }

        guard let proof else {
            if mlsClient.isGroupLoaded(cid: cid.rawValue) {
                trace.info(
                    stage: "external_join_recovery_finished",
                    source: "recovery",
                    result: "group_already_loaded",
                    receipt: "none",
                    groupLoaded: true
                )
                completion(nil)
                return true
            }
            return false
        }

        trace.info(
            stage: "join_receipt_recovery_started",
            source: "recovery",
            receipt: proof.status.rawValue,
            groupLoaded: mlsClient.isGroupLoaded(cid: cid.rawValue),
            localEpoch: proof.epoch
        )
        switch proof.status {
        case .merged:
            guard mlsClient.isGroupLoaded(cid: cid.rawValue) else {
                try? durableInboxStore.discardLocalJoinReceipt(accountId: accountId, scopeCid: cid.rawValue)
                trace.info(
                    stage: "join_receipt_discarded",
                    source: "recovery",
                    result: "fresh_join_required",
                    reason: "merged_group_missing",
                    receipt: "none",
                    groupLoaded: false
                )
                return false
            }
            trace.info(
                stage: "external_join_recovery_finished",
                source: "recovery",
                result: "awaiting_external_commit",
                receipt: proof.status.rawValue,
                groupLoaded: true,
                localEpoch: proof.epoch
            )
            completion(nil)
            return true
        case .serverAccepted:
            guard mlsClient.isGroupLoaded(cid: cid.rawValue) else {
                try? durableInboxStore.discardLocalJoinReceipt(accountId: accountId, scopeCid: cid.rawValue)
                trace.info(
                    stage: "join_receipt_discarded",
                    source: "recovery",
                    result: "fresh_join_required",
                    reason: "accepted_group_missing",
                    receipt: "none",
                    groupLoaded: false
                )
                return false
            }
            do {
                let (groupInfo, epoch) = try performMlsMutation(cidString: cid.rawValue) {
                    try self.mlsClient.mergePendingCommit(in: cid)
                    let group = try self.mlsClient.loadGroup(with: cid.rawValue)
                    return (try self.mlsClient.exportGroupInfo(of: group), group.epoch())
                }
                try durableInboxStore.markLocalJoinMerged(
                    accountId: accountId,
                    scopeCid: cid.rawValue,
                    firstDecryptableEpoch: epoch
                )
                if let marker = mlsClient.loadPendingGenerationJoin(cid: cid.rawValue),
                   marker.status == "external_join_prepared" {
                    try mlsClient.saveGenerationMarker(
                        .init(
                            cid: marker.cid,
                            generation: marker.generation,
                            groupId: marker.groupId,
                            epoch: epoch,
                            status: "active",
                            operationId: marker.operationId
                        )
                    )
                    mlsClient.removePendingGenerationJoin(cid: cid.rawValue)
                }
                normalizeHistoricalApplications(cid: cid)
                trace.info(
                    stage: "external_join_recovery_merged",
                    source: "recovery",
                    result: "group_info_publish_required",
                    receipt: "merged",
                    groupLoaded: true,
                    localEpoch: epoch
                )
                uploadGroupInfo(
                    in: cid,
                    groupInfo: groupInfo,
                    epoch: Int(epoch),
                    completion: completion
                )
            } catch {
                trace.failure(
                    stage: "external_join_recovery_failed",
                    source: "recovery",
                    error: error,
                    receipt: joinReceiptTraceStatus(for: cid.rawValue),
                    groupLoaded: mlsClient.isGroupLoaded(cid: cid.rawValue)
                )
                completion(error)
            }
            return true
        case .prepared where mlsClient.loadPendingGenerationJoin(cid: cid.rawValue)?.externalJoinBody != nil:
            do {
                guard let marker = mlsClient.loadPendingGenerationJoin(cid: cid.rawValue),
                    let candidate = try performMlsMutation(cidString: cid.rawValue, { try self.mlsClient.resumeExternalJoinCandidate(cid: cid.rawValue) }) else {
                    throw ClientError.Unexpected("External join candidate unavailable")
                }
                requestExternalJoin(
                    to: cid,
                    externalJoinResult: candidate,
                    groupGeneration: Int(marker.generation),
                    groupId: marker.groupId,
                    freshlyPrepared: false,
                    replaceRetainedGroup: replaceRetainedGroup || (marker.isResync == true),
                    completion: completion
                )
            } catch { completion(error) }
            return true
        case .prepared, .finalized:
            try? performMlsMutation(cidString: cid.rawValue) {
                try? self.mlsClient.clearPendingCommit(in: cid)
                if self.mlsClient.isGroupLoaded(cid: cid.rawValue) {
                    try self.mlsClient.deleteGroup(cid: cid.rawValue)
                }
            }
            try? durableInboxStore.discardLocalJoinReceipt(accountId: accountId, scopeCid: cid.rawValue)
            mlsClient.removePendingGenerationJoin(cid: cid.rawValue)
            trace.info(
                stage: "join_receipt_discarded",
                source: "recovery",
                result: "fresh_join_required",
                reason: proof.status == .prepared ? "prepared_unproven" : "finalized_stale",
                receipt: "none",
                groupLoaded: mlsClient.isGroupLoaded(cid: cid.rawValue),
                localEpoch: proof.epoch
            )
            return false
        }
    }
    
    private func requestExternalJoin(
        to cid: ChannelId,
        externalJoinResult: ExternalJoinResult,
        groupGeneration: Int,
        groupId: Data?,
        freshlyPrepared: Bool = false,
        replaceRetainedGroup: Bool = false,
        externalJoinSpan: StartupPhaseToken? = nil,
        completion: @escaping (Error?) -> Void
    ) {
        let joinSpan = externalJoinSpan ?? syncStartupTelemetry?.beginStartupPhase(.externalJoin)
        let completion: (Error?) -> Void = { [weak self] error in
            joinSpan?.end()
            if error == nil, let self {
                self.syncLock.lock()
                self.recentlyExternalJoinedScopes.insert(cid.rawValue)
                self.syncLock.unlock()
            }
            completion(error)
        }
        let trace = E2eeJoinTrace.Context(cid: cid.rawValue)
        guard let accountId = mlsClient.userId,
              let requestDeviceId = mlsClient.currentDeviceId else {
            let error = ClientError.Unexpected("External join requires an authenticated MLS device.")
            trace.failure(
                stage: "external_join_identity_missing",
                source: "external_join",
                error: error,
                receipt: joinReceiptTraceStatus(for: cid.rawValue),
                groupLoaded: mlsClient.isGroupLoaded(cid: cid.rawValue)
            )
            completion(error)
            return
        }
        let identityOwner = mlsClient.identity
        let targetEpoch = externalJoinResult.group.epoch()
        let commitHash = Data(SHA256.hash(data: Data(externalJoinResult.commit)))
        trace.info(
            stage: "join_receipt_preparing",
            source: "external_join",
            receipt: joinReceiptTraceStatus(for: cid.rawValue),
            groupLoaded: true,
            localEpoch: targetEpoch
        )
        do {
            if groupGeneration > 0 && mlsClient.loadPendingGenerationJoin(cid: cid.rawValue) == nil {
                guard let groupId else {
                    throw ClientError.Unexpected(
                        "Generation-aware external join requires authoritative GroupId."
                    )
                }
                try mlsClient.savePendingGenerationJoin(
                    .init(
                        cid: cid.rawValue,
                        generation: UInt64(groupGeneration),
                        groupId: groupId,
                        epoch: targetEpoch,
                        status: "external_join_prepared",
                        operationId: nil
                    )
                )
            }
            if let previous = try durableInboxStore.localJoinReceiptProof(accountId: accountId, scopeCid: cid.rawValue) {
                guard previous.epoch == targetEpoch, previous.commitHash == commitHash, previous.requestDeviceId == requestDeviceId else {
                    throw ClientError("External join local receipt changed")
                }
            } else {
            try durableInboxStore.prepareLocalJoinReceipt(
                accountId: accountId,
                scopeCid: cid.rawValue,
                epoch: targetEpoch,
                commitHash: commitHash,
                requestDeviceId: requestDeviceId
            )
            }
        } catch {
            trace.failure(
                stage: "join_receipt_prepare_failed",
                source: "external_join",
                error: error,
                receipt: joinReceiptTraceStatus(for: cid.rawValue),
                groupLoaded: mlsClient.isGroupLoaded(cid: cid.rawValue),
                localEpoch: targetEpoch
            )
            completion(error)
            return
        }
        trace.info(
            stage: "join_receipt_prepared",
            source: "external_join",
            result: "external_commit_request_required",
            receipt: "prepared",
            groupLoaded: true,
            localEpoch: targetEpoch
        )
        let inlineGI: Data
        do { inlineGI = try performMlsMutation(cidString: cid.rawValue) { try self.mlsClient.exportGroupInfo(of: externalJoinResult.group) } }
        catch { completion(error); return }
        let body = ExternalJoinRequestBody(commit: externalJoinResult.commit,
                                           epoch: Int(targetEpoch),
                                           groupInfo: inlineGI,
                                           operationId: mlsClient.loadPendingGenerationJoin(cid: cid.rawValue)?.operationId ?? UUID().uuidString.lowercased(),
                                           groupGeneration: groupGeneration,
                                           groupId: groupId,
                                           projectId: cid.projectId,
                                           isResync: externalJoinResult.isResync)
        let isResyncFlow = externalJoinResult.isResync || replaceRetainedGroup
        let removedOwnLeafIndex = externalJoinResult.removedOwnLeafIndex
        submitAtomicExternalJoin(
            cid: cid,
            body: body,
            freshlyPrepared: freshlyPrepared,
            replaceRetainedGroup: replaceRetainedGroup,
            isResync: externalJoinResult.isResync,
            removedOwnLeafIndex: removedOwnLeafIndex
        ) { [weak self] result in
            guard let self else {
                return
            }
            switch result {
            case .success(let acceptance):
                let acceptedCandidate = acceptance.candidate
                trace.info(
                    stage: "external_commit_accepted",
                    source: "external_join",
                    result: "accepted",
                    receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                    groupLoaded: self.mlsClient.isGroupLoaded(cid: cid.rawValue),
                    localEpoch: targetEpoch
                )
                do {
                    if try durableInboxStore.localJoinReceiptProof(accountId: accountId, scopeCid: cid.rawValue)?.status != .merged {
                    try durableInboxStore.markLocalJoinServerAccepted(
                        accountId: accountId,
                        scopeCid: cid.rawValue
                    )
                    }
                    let (groupInfo, epoch) = try performMlsMutation(cidString: cid.rawValue) {
                        guard self.mlsClient.userId == accountId, self.mlsClient.currentDeviceId == requestDeviceId,
                            self.mlsClient.identity === identityOwner else { throw ClientError("External join owner changed") }
                        try self.mlsClient.assertExternalJoinCandidateCurrent(cid: cid.rawValue)
                        if externalJoinResult.group.hasPendingCommit() { try self.mlsClient.mergePendingCommit(in: cid) }
                        let group = externalJoinResult.group
                        try self.mlsClient.activateExternalJoinCandidate(cid: cid.rawValue, expected: acceptedCandidate, group: group)
                        return (try self.mlsClient.exportGroupInfo(of: group), group.epoch())
                    }
                    try durableInboxStore.markLocalJoinMerged(
                        accountId: accountId,
                        scopeCid: cid.rawValue,
                        firstDecryptableEpoch: epoch
                    )
                    try performMlsMutation(cidString: cid.rawValue) {
                        try self.mlsClient.finishExternalJoinCandidate(cid: cid.rawValue, expected: acceptedCandidate)
                    }
                    let retainedWelcome = try durableInboxStore.hasNoMatchingKeyPackageJoinPrerequisite(
                        accountId: accountId, scopeCid: cid.rawValue
                    )
                    try durableInboxStore.clearNoMatchingKeyPackageJoinPrerequisite(
                        accountId: accountId,
                        scopeCid: cid.rawValue
                    )
                    if !retainedWelcome, self.isPristineJoinBase(acceptedCandidate),
                       let cursor = acceptance.initialCursor, let owner = self.bootstrapOwnerStamp(),
                       self.mlsClient.userId == accountId, self.mlsClient.currentDeviceId == requestDeviceId,
                       self.mlsClient.identity === identityOwner,
                       let marker = self.mlsClient.loadGenerationMarker(cid: cid.rawValue) {
                        let hint = InitialJoinSyncAnchor(owner: owner, cid: cid.rawValue, deviceId: requestDeviceId,
                            commitHash: commitHash, epoch: epoch, marker: marker, cursor: cursor)
                        // Optional optimization; a failed write retains the membership fallback.
                        if let bytes = try? JSONEncoder().encode(hint) {
                            try? self.mlsClient.writeRecoveryCheckpoint(bytes, key: self.initialJoinSyncKey(cid.rawValue, owner: owner))
                        }
                    }
                    normalizeHistoricalApplications(cid: cid)
                    if !freshlyPrepared {
                        if isResyncFlow || self.resyncCoordinator.state(for: cid.rawValue).attemptCount > 0 {
                            self.resyncCoordinator.recordLostResponseRecovered(
                                cid: cid.rawValue,
                                isResync: externalJoinResult.isResync,
                                removedOwnLeafIndex: removedOwnLeafIndex,
                                endpoint: "single"
                            )
                        }
                    } else if isResyncFlow {
                        self.resyncCoordinator.recordSuccess(
                            cid: cid.rawValue,
                            isResync: externalJoinResult.isResync,
                            removedOwnLeafIndex: removedOwnLeafIndex,
                            endpoint: "single"
                        )
                    }
                    if self.trackedReadiness(for: cid.rawValue) == .degradedNeedsUserRetry {
                        self.setReadiness(.syncing, for: cid.rawValue)
                    }
                    trace.info(
                        stage: "external_commit_merged",
                        source: "external_join",
                        result: "group_info_accepted_inline",
                        receipt: "merged",
                        groupLoaded: true,
                        localEpoch: epoch
                    )
                    // GI was durably accepted with the commit; no second publication request.
                    _ = groupInfo
                    completion(nil)
                } catch (let error) {
                    trace.failure(
                        stage: "external_commit_merge_failed",
                        source: "external_join",
                        error: error,
                        receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                        groupLoaded: self.mlsClient.isGroupLoaded(cid: cid.rawValue),
                        localEpoch: targetEpoch
                    )
                    completion(error)
                }
            case .failure(let error):
                trace.failure(
                    stage: "external_commit_request_failed",
                    source: "external_join",
                    error: error,
                    receipt: self.joinReceiptTraceStatus(for: cid.rawValue),
                    groupLoaded: self.mlsClient.isGroupLoaded(cid: cid.rawValue),
                    localEpoch: targetEpoch
                )
                completion(error)
            }
        }
    }
    
    private struct InitialJoinSyncAnchor: Codable {
        let owner: Data
        let cid: String
        let deviceId: String
        let commitHash: Data
        let epoch: UInt64
        let marker: MlsClient.GroupGenerationMarker
        let cursor: ScopeSyncCursorPayload
    }

    private func initialJoinSyncKey(_ cid: String, owner: Data) -> String {
        "initial_join_sync_v1:" + SHA256.hash(data: owner).map { String(format: "%02x", $0) }.joined() + ":" + cid
    }

    private func isPristineJoinBase(_ candidate: MlsClient.GroupGenerationMarker) -> Bool {
        guard candidate.candidateFenceVersion == 1, candidate.candidateBaseEpoch == nil,
              let bytes = candidate.candidateBaseMarker else { return false }
        do { return try JSONDecoder().decode(MlsClient.GroupGenerationMarker?.self, from: bytes) == nil }
        catch { return false }
    }

    private typealias AtomicJoinAcceptance = (candidate: MlsClient.GroupGenerationMarker, initialCursor: ScopeSyncCursorPayload?)

    struct ValidatedInlineExternalJoinAcceptance: Equatable {
        let eventId: String
        let initialCursor: ScopeSyncCursorPayload?
    }

    static func matchesExpectedExternalJoinGroupId(_ rawGroupId: String?, expectedGroupId: Data?) -> Bool {
        if let rawGroupId {
            guard let decoded = Data(base64Encoded: rawGroupId), let expectedGroupId else {
                return false
            }
            return decoded == expectedGroupId
        }
        return expectedGroupId == nil
    }

    /// Strictly validates an inline `external_join_receipt` from `POST /external_join` `200 OK`
    /// against the frozen candidate before allowing local activation without `GET /receipt` (`B06`).
    ///
    /// Returns `nil` on ANY mismatch or missing required proof so the caller falls back cleanly to
    /// `GET /v1/e2ee/channels/{type}/{id}/external_join/operations/{operation_id}`.
    static func validatedInlineExternalJoinAcceptance(
        receipt: InlineExternalJoinReceiptPayload,
        acceptanceCursor: ExternalJoinAcceptanceCursorPayload?,
        expectedOperationId: String,
        expectedCid: String,
        expectedGeneration: UInt64,
        expectedEpoch: UInt64,
        expectedGroupId: Data?,
        expectedCommitSha256: String,
        expectedGroupInfoSha256: String
    ) -> ValidatedInlineExternalJoinAcceptance? {
        guard receipt.version == 1,
              receipt.state == "accepted",
              (receipt.deliveryPending ?? false) == false,
              receipt.operationId == expectedOperationId,
              receipt.cid == expectedCid,
              receipt.groupGeneration == expectedGeneration,
              receipt.epoch == expectedEpoch,
              receipt.commitSha256 == expectedCommitSha256,
              receipt.groupInfoSha256 == expectedGroupInfoSha256,
              matchesExpectedExternalJoinGroupId(receipt.groupId, expectedGroupId: expectedGroupId),
              let eventId = receipt.eventId,
              !eventId.isEmpty,
              UUID(uuidString: eventId) != nil,
              eventId.lowercased() != zeroEventId else {
            return nil
        }

        guard let context = receipt.acceptanceContext,
              context["version"].number == 1,
              context["provenance"].string == "bellboy_transition_v1",
              context["event_id"].string == eventId,
              context["cid"].string == expectedCid,
              context["group_generation"].number == expectedGeneration,
              context["epoch"].number == expectedEpoch,
              context["payload_sha256"].string == expectedCommitSha256,
              let contextAcceptedAt = context["accepted_at"].number,
              contextAcceptedAt > 0,
              contextAcceptedAt <= ScopeSyncCursorPayload.maxValidRFC3339EpochSeconds else {
            return nil
        }

        var parsedReceiptAcceptedAt: (seconds: Int64, nanoseconds: Int32)?
        if let acceptedAtRaw = receipt.acceptedAt {
            guard let parsed = ScopeSyncCursorPayload.parseRFC3339Timestamp(acceptedAtRaw),
                  parsed.seconds > 0,
                  UInt64(parsed.seconds) <= ScopeSyncCursorPayload.maxValidRFC3339EpochSeconds,
                  UInt64(parsed.seconds) == contextAcceptedAt else {
                return nil
            }
            parsedReceiptAcceptedAt = parsed
        }

        let initialCursor: ScopeSyncCursorPayload?
        if let acceptanceCursor,
           acceptanceCursor.eventId == eventId,
           let parsedCursor = ScopeSyncCursorPayload.parseRFC3339Timestamp(acceptanceCursor.createdAt),
           parsedCursor.seconds > 0,
           UInt64(parsedCursor.seconds) == contextAcceptedAt,
           (parsedReceiptAcceptedAt == nil
                || (parsedCursor.seconds == parsedReceiptAcceptedAt!.seconds
                    && parsedCursor.nanoseconds == parsedReceiptAcceptedAt!.nanoseconds)),
           let overlapAnchor = acceptanceCursor.overlapAnchorCursor() {
            initialCursor = overlapAnchor
        } else {
            initialCursor = cursor(fromMilliseconds: Int64(contextAcceptedAt) * 1000)
        }

        return ValidatedInlineExternalJoinAcceptance(eventId: eventId, initialCursor: initialCursor)
    }

    private struct AtomicJoinReceipt: Decodable {
        let version: Int
        let operation_id: String
        let cid: String
        let state: String
        let delivery_pending: Bool?
        let group_generation: UInt64?
        let epoch: UInt64?
        let group_id: String?
        let commit_sha256: String?
        let group_info_sha256: String?
        let event_id: String?
        let accepted_at: String?
        let rejection_reason: String?
        let rejected_at: String?
        let acceptance_context: E2eeArchiveWire?

        var initialCursor: ScopeSyncCursorPayload? {
            guard let context = acceptance_context, let event = event_id,
                  !event.isEmpty, UUID(uuidString: event) != nil, event.lowercased() != E2eRepository.zeroEventId,
                  let generation = group_generation, let epoch, let digest = commit_sha256,
                  context["version"].number == 1, context["provenance"].string == "bellboy_transition_v1",
                  context["event_id"].string == event, context["cid"].string == cid,
                  context["group_generation"].number == generation, context["epoch"].number == epoch,
                  context["payload_sha256"].string == digest,
                  let second = context["accepted_at"].number, second > 0,
                  second <= ScopeSyncCursorPayload.maxValidRFC3339EpochSeconds else { return nil }
            return E2eRepository.cursor(fromMilliseconds: Int64(second) * 1000)
        }
    }

    private func submitAtomicExternalJoin(
        cid: ChannelId,
        body: ExternalJoinRequestBody,
        freshlyPrepared: Bool,
        replaceRetainedGroup: Bool = false,
        isResync: Bool = false,
        removedOwnLeafIndex: UInt32? = nil,
        completion: @escaping (Result<AtomicJoinAcceptance, Error>) -> Void
    ) {
        do {
            guard let account = mlsClient.userId, var marker = mlsClient.loadPendingGenerationJoin(cid: cid.rawValue) else {
                throw ClientError.Unexpected("Isolated external join checkpoint required")
            }
            let alreadyPersistedBody = marker.externalJoinBody != nil
            let isFreshSubmission = freshlyPrepared && !alreadyPersistedBody
            let encoded = try marker.externalJoinBody ?? JSONEncoder.ermis.encode(body)
            guard let json = try JSONSerialization.jsonObject(with: encoded) as? [String: Any],
                let operation = json["operation_id"] as? String, UUID(uuidString: operation) != nil,
                let commitString = json["commit"] as? String, let commit = Data(base64Encoded: commitString),
                let giString = json["group_info"] as? String, let gi = Data(base64Encoded: giString) else {
                throw ClientError.Unexpected("External join checkpoint invalid")
            }
            marker.externalJoinBody = encoded
            try mlsClient.savePendingGenerationJoin(marker)
            let identityOwner = mlsClient.identity, deviceOwner = mlsClient.currentDeviceId
            let frozen = marker
            let current: () throws -> Void = { [weak self] in
                guard let self, self.mlsClient.userId == account, self.mlsClient.currentDeviceId == deviceOwner,
                    self.mlsClient.identity === identityOwner,
                    self.mlsClient.loadPendingGenerationJoin(cid: cid.rawValue) == frozen else {
                    throw ClientError.Unexpected("External join owner changed")
                }
            }
            let hash: (Data) -> String = { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
            let commitSha256 = hash(commit)
            let giSha256 = hash(gi)
            let expectedGroupId: Data? = frozen.generation > 0 ? frozen.groupId : nil
            let observedIsResync = frozen.isResync ?? isResync
            let observedLeaf = frozen.removedOwnLeafIndex ?? removedOwnLeafIndex
            let isResyncSubmission = observedIsResync || replaceRetainedGroup
            let dispatchStateLock = NSLock()
            var submissionSlotConsumed = false
            var failureAccounted = false

            let markSubmissionSlotConsumed: () -> Void = {
                dispatchStateLock.lock()
                submissionSlotConsumed = true
                dispatchStateLock.unlock()
            }
            let consumeFailureAccountingIfNeeded: () -> Bool = {
                dispatchStateLock.lock()
                defer { dispatchStateLock.unlock() }
                guard submissionSlotConsumed, !failureAccounted else { return false }
                failureAccounted = true
                return true
            }
            let markFailureAccountedAndReadSlot: () -> Bool = {
                dispatchStateLock.lock()
                defer { dispatchStateLock.unlock() }
                let hadSlot = submissionSlotConsumed
                failureAccounted = true
                return hadSlot
            }

            let completeFailure: (Error) -> Void = { [weak self] error in
                if let self, isResyncSubmission, consumeFailureAccountingIfNeeded() {
                    let recorded = self.resyncCoordinator.recordFailure(
                        cid: cid.rawValue,
                        isResync: observedIsResync,
                        removedOwnLeafIndex: observedLeaf,
                        consumeAttempt: false,
                        endpoint: "single"
                    )
                    if recorded.isDegradedNeedsUserRetry {
                        self.setReadiness(.degradedNeedsUserRetry, for: cid.rawValue)
                    }
                }
                completion(.failure(error))
            }

            let receiptEndpoint = Endpoint<AtomicJoinReceipt>(
                path: .mlsControl("v1/e2ee/channels/\(cid.apiPath)/external_join/operations/\(operation)"),
                method: .get,
                needDeviceId: true
            )
            let settle: (Result<AtomicJoinReceipt, Error>) -> Void = { [weak self] result in
                do {
                    try current()
                    let receipt = try result.get()
                    guard receipt.version == 1, receipt.operation_id == operation, receipt.cid == cid.rawValue,
                        receipt.group_generation == frozen.generation, receipt.epoch == frozen.epoch,
                        receipt.commit_sha256 == commitSha256, receipt.group_info_sha256 == giSha256,
                        Self.matchesExpectedExternalJoinGroupId(receipt.group_id, expectedGroupId: expectedGroupId) else {
                        throw ClientError.Unexpected("External join outcome unknown or inconsistent")
                    }
                    if receipt.state == "rejected", receipt.rejection_reason == "head_conflict", receipt.rejected_at != nil {
                        guard let self, let deviceOwner else { throw ClientError("External join rejection owner changed") }
                        try self.performMlsMutation(cidString: cid.rawValue) {
                            try current()
                            // If the app stops between writes, the durable candidate can still
                            // re-query its exact rejection before another operation is prepared.
                            try self.durableInboxStore.discardLocalJoinReceipt(accountId: account, scopeCid: cid.rawValue,
                                expected: .init(commitHash: Data(SHA256.hash(data: commit)), epoch: frozen.epoch,
                                                requestDeviceId: deviceOwner, status: .prepared))
                            try current()
                            guard self.mlsClient.removePendingGenerationJoin(cid: cid.rawValue, expected: frozen) else {
                                throw ClientError("External join rejection retirement failed")
                            }
                        }
                        let hadSlot = markFailureAccountedAndReadSlot()
                        if isResyncSubmission {
                            if hadSlot {
                                // Current call dispatched a POST (slot already consumed): record
                                // failure telemetry & degrade if attemptCount reached maxAttempts
                                // without double-charging the attempt counter.
                                let recorded = self.resyncCoordinator.recordFailure(
                                    cid: cid.rawValue,
                                    isResync: observedIsResync,
                                    removedOwnLeafIndex: observedLeaf,
                                    consumeAttempt: false,
                                    endpoint: "single"
                                )
                                if recorded.isDegradedNeedsUserRetry {
                                    self.setReadiness(.degradedNeedsUserRetry, for: cid.rawValue)
                                    throw ExternalJoinResyncBudgetExhaustedError(
                                        cid: cid.rawValue,
                                        attemptCount: recorded.attemptCount,
                                        maxAttempts: MlsExternalCommitResyncCoordinator.maxResyncAttempts
                                    )
                                }
                            } else if self.resyncCoordinator.isDegradedNeedsUserRetry(cid: cid.rawValue) {
                                // Pre-send receipt lookup is 100% free (0 attempts consumed); if
                                // budget is already exhausted, block launching a replacement POST.
                                self.setReadiness(.degradedNeedsUserRetry, for: cid.rawValue)
                                throw ExternalJoinResyncBudgetExhaustedError(
                                    cid: cid.rawValue,
                                    attemptCount: self.resyncCoordinator.state(for: cid.rawValue).attemptCount,
                                    maxAttempts: MlsExternalCommitResyncCoordinator.maxResyncAttempts
                                )
                            }
                        }
                        throw ExternalJoinHeadConflict(generation: frozen.generation, attemptedEpoch: frozen.epoch,
                                                       groupId: frozen.generation == 0 ? nil : frozen.groupId)
                    }
                    guard receipt.state == "accepted",
                          let eventId = receipt.event_id,
                          !eventId.isEmpty,
                          UUID(uuidString: eventId) != nil,
                          eventId.lowercased() != Self.zeroEventId else {
                        throw ClientError.Unexpected("External join outcome unknown")
                    }
                    log.info("session_join operation_id=\(operation.lowercased()) stage=accepted", subsystems: .mls)
                    completion(.success((candidate: frozen, initialCursor: receipt.initialCursor)))
                } catch { completeFailure(error) }
            }

            let fetchReceiptFallback: () -> Void = { [weak self] in
                do {
                    try current()
                    log.info("session_join operation_id=\(operation.lowercased()) stage=receipt", subsystems: .mls)
                    let fallbackReceiptSpan = self?.syncStartupTelemetry?.beginStartupPhase(.receipt)
                    self?.apiClient.request(endpoint: receiptEndpoint) { receiptResult in
                        fallbackReceiptSpan?.end()
                        settle(receiptResult)
                    }
                } catch { completeFailure(error) }
            }

            let submitPost: () -> Void = { [weak self] in
                do {
                    try current()
                    guard !gi.isEmpty, gi.count <= 1024 * 1024 else {
                        throw ClientError.Unexpected("Invalid external join GroupInfo size")
                    }
                    // B09-PARITY-10: Gate and charge EVERY actual resync POST submission (both
                    // fresh and resumed `outcome_unknown` replay) BEFORE HTTP dispatch. If blocked
                    // by budget exhaustion or active cooldown, preserve the persisted candidate
                    // checkpoint untouched so a later canonical `accepted` receipt still recovers
                    // with 0 extra POSTs.
                    if isResyncSubmission, let self {
                        switch self.resyncCoordinator.acquireSubmissionSlot(
                            cid: cid.rawValue,
                            isResync: observedIsResync,
                            removedOwnLeafIndex: observedLeaf,
                            endpoint: "single"
                        ) {
                        case .allowed:
                            markSubmissionSlotConsumed()
                        case .degradedNeedsUserRetry(let attempts):
                            self.setReadiness(.degradedNeedsUserRetry, for: cid.rawValue)
                            completion(.failure(ExternalJoinResyncBudgetExhaustedError(
                                cid: cid.rawValue,
                                attemptCount: attempts,
                                maxAttempts: MlsExternalCommitResyncCoordinator.maxResyncAttempts
                            )))
                            return
                        case .cooldownActive(let remainingSeconds, let attempts):
                            completion(.failure(ExternalJoinResyncCooldownError(
                                cid: cid.rawValue,
                                retryAfterSeconds: remainingSeconds,
                                attemptCount: attempts,
                                isDegradedNeedsUserRetry: false,
                                source: "local_cooldown"
                            )))
                            return
                        }
                    }
                    log.info("session_join operation_id=\(operation.lowercased()) stage=submit", subsystems: .mls)
                    self?.apiClient.request(
                        endpoint: Endpoint<ChannelPayload>(
                            path: .externalJoin(cid),
                            method: .post,
                            body: encoded,
                            needDeviceId: true
                        )
                    ) { postResult in
                        do {
                            try current()
                            if case .failure(let postError) = postResult,
                               let self,
                               let retryAfterSeconds = MlsExternalCommitResyncCoordinator.extractCooldownRetryAfterSeconds(
                                   from: postError,
                                   nowEpochSeconds: Int64(self.resyncCoordinator.nowEpochSeconds())
                               ) {
                                // B09 / B09-PARITY-15: Only retire the prepared local receipt and
                                // pending generation marker when Bellboy rejected a FRESH
                                // first-time submission (`isFreshSubmission == true`) before DB
                                // mutation. When a resumed candidate (`!isFreshSubmission`) replays
                                // after `outcome_unknown` and hits HTTP 429, an earlier overlapping
                                // submission of the same `operation_id` can still commit on Bellboy
                                // — MUST preserve both durable records so canonical `accepted`
                                // receipt-only recovery can still settle without another POST!
                                if isFreshSubmission, let deviceOwner {
                                    try? self.performMlsMutation(cidString: cid.rawValue) {
                                        try? current()
                                        try? self.durableInboxStore.discardLocalJoinReceipt(
                                            accountId: account,
                                            scopeCid: cid.rawValue,
                                            expected: .init(
                                                commitHash: Data(SHA256.hash(data: commit)),
                                                epoch: frozen.epoch,
                                                requestDeviceId: deviceOwner,
                                                status: .prepared
                                            )
                                        )
                                        _ = self.mlsClient.removePendingGenerationJoin(cid: cid.rawValue, expected: frozen)
                                    }
                                }
                                let hadSlot = markFailureAccountedAndReadSlot()
                                let recorded = self.resyncCoordinator.recordCooldownExceeded(
                                    cid: cid.rawValue,
                                    isResync: observedIsResync,
                                    removedOwnLeafIndex: observedLeaf,
                                    retryAfterSeconds: retryAfterSeconds,
                                    consumeAttempt: !hadSlot,
                                    endpoint: "single"
                                )
                                if recorded.isDegradedNeedsUserRetry {
                                    self.setReadiness(.degradedNeedsUserRetry, for: cid.rawValue)
                                }
                                completion(.failure(ExternalJoinResyncCooldownError(
                                    cid: cid.rawValue,
                                    retryAfterSeconds: retryAfterSeconds,
                                    attemptCount: recorded.attemptCount,
                                    isDegradedNeedsUserRetry: recorded.isDegradedNeedsUserRetry,
                                    source: "server_429"
                                )))
                                return
                            }
                            if case .success(let response) = postResult,
                               let inlineReceipt = response.externalJoinReceipt,
                               let validated = Self.validatedInlineExternalJoinAcceptance(
                                   receipt: inlineReceipt,
                                   acceptanceCursor: response.acceptanceCursor,
                                   expectedOperationId: operation,
                                   expectedCid: cid.rawValue,
                                   expectedGeneration: frozen.generation,
                                   expectedEpoch: frozen.epoch,
                                   expectedGroupId: expectedGroupId,
                                   expectedCommitSha256: commitSha256,
                                   expectedGroupInfoSha256: giSha256
                               ) {
                                log.info("session_join operation_id=\(operation.lowercased()) stage=accepted", subsystems: .mls)
                                if let acceptanceCursor = response.acceptanceCursor,
                                   acceptanceCursor.overlapAnchorCursor() != nil {
                                    self?.syncLock.lock()
                                    self?.externalJoinAcceptanceCursors[cid.rawValue] = acceptanceCursor
                                    self?.syncLock.unlock()
                                }
                                completion(.success((candidate: frozen, initialCursor: validated.initialCursor)))
                                return
                            }
                            fetchReceiptFallback()
                        } catch { completeFailure(error) }
                    }
                } catch { completeFailure(error) }
            }

            if isFreshSubmission {
                submitPost()
            } else {
                log.info("session_join operation_id=\(operation.lowercased()) stage=receipt", subsystems: .mls)
                let firstReceiptSpan = syncStartupTelemetry?.beginStartupPhase(.receipt)
                apiClient.request(endpoint: receiptEndpoint) { first in
                    firstReceiptSpan?.end()
                    do {
                        try current()
                        let receipt = try first.get()
                        if receipt.state != "outcome_unknown" { settle(first); return }
                        submitPost()
                    } catch { completeFailure(error) }
                }
            }
        } catch { completion(.failure(error)) }
    }

    private func uploadGroupInfo(in cid: ChannelId, groupInfo: Data, epoch: Int, completion: @escaping (Error?) -> Void) {
        let marker = mlsClient.loadGenerationMarker(cid: cid.rawValue)
        let body = UploadGroupInfoRequestBody(groupInfo: groupInfo, epoch: epoch,
            expected: GiPublicationTarget(groupGeneration: marker?.generation ?? 0, groupId: marker?.groupId?.base64EncodedString()))
        apiClient.request(endpoint: .uploadGroupInfo(cid: cid, body: body)) { [weak self] result in
            switch result {
            case .success:
                completion(nil)
            case .failure(let error):
                completion(error)
            }
        }
    }
    
    /// Resolves the channel id whose MLS group should be used for crypto operations in `cid`.
    ///
    /// Canonical metadata selects a topic's own group or its shared parent group.
    /// Old rows retain the parent fallback. If metadata can't be resolved (e.g.
    /// its row isn't in the DB yet) the topic cid is returned unchanged — the caller then
    /// fails to load a group and the message is buffered for retry, same as any missing group.
    func mlsGroupCid(for cid: ChannelId) -> ChannelId {
        guard cid.type == .topic else { return cid }
        var resolved = cid
        e2eReadContext.performAndWait {
            guard let dto = ChannelDTO.load(cid: cid, context: e2eReadContext),
                  let parentCid = try? ChannelId(cid: dto.mlsGroupCid) else { return }
            resolved = parentCid
        }
        return resolved
    }

    func groupGeneration(for cid: ChannelId) -> Int {
        let effectiveCid = mlsGroupCid(for: cid)
        return Int(mlsClient.loadGenerationMarker(cid: effectiveCid.rawValue)?.generation ?? 0)
    }

    // Existing coalesced sync wakes the message repository; it owns HTTP and projection.
    var resumeOutgoingReconciliation: (() -> Void)?
    func pendingOutgoingReconciliations() throws -> [MlsSendIntent] {
        try performMlsMutation(cidString: "__send_intent__") {
            try self.mlsClient.sendIntentStore().pendingReconciliations(owner: self.mlsClient.sendIntentOwner())
        }
    }

    func hasBlockingDispatchedOutgoingIntent(cid: ChannelId, excludingUuid: String) throws -> Bool {
        try performMlsMutation(cidString: cid.rawValue) {
            try self.mlsClient.sendIntentStore().hasBlockingDispatchedIntent(
                owner: self.mlsClient.sendIntentOwner(),
                cid: cid.rawValue,
                excludingUuid: excludingUuid
            )
        }
    }

    private func captureSendOwnerFence() throws -> () throws -> Void {
        guard let identity = mlsClient.identity, let user = mlsClient.userId,
              let device = mlsClient.currentDeviceId else { throw MlsSendIntentError.conflict }
        return { [weak self] in
            guard let self, self.mlsClient.hasSetup, self.mlsClient.identity === identity,
                  self.mlsClient.userId == user, self.mlsClient.currentDeviceId == device else {
                throw MlsSendIntentError.conflict
            }
        }
    }

    func outgoingSendIntent(uuid: String) throws -> MlsSendIntent? {
        guard mlsClient.hasSetup else { return nil }
        return try performMlsMutation(cidString: "__send_intent__") {
            try self.mlsClient.sendIntentStore().load(uuid: uuid.lowercased(), owner: self.mlsClient.sendIntentOwner())
        }
    }

    func prepareOutgoingSend(_ request: MessageRequestBody, payload: E2ePayload, cid: ChannelId) throws -> MlsSendIntent {
        let groupCid = mlsGroupCid(for: cid).rawValue
        return try performMlsMutation(cidString: groupCid) {
            let owner = try self.mlsClient.sendIntentOwner()
            let assertCurrent = try self.captureSendOwnerFence()
            let store = try self.mlsClient.sendIntentStore()
            var record = try store.load(uuid: request.id.lowercased(), owner: owner)
            if let existing = record {
                guard existing.cid == groupCid else { throw MlsSendIntentError.conflict }
                if existing.phase == .failedUnsealed { throw MlsSendIntentError.explicitRetryRequired }
                if existing.phase == .accepted || existing.phase == .canceled { throw MlsSendIntentError.terminal }
                if existing.ciphertext != nil { return existing }
            }
            if let control = try self.installedRecoveryControl(cid: groupCid), control.control.action == .manualInterventionRequired {
                throw ClientError.Unexpected("mls_manual_intervention_required")
            }
            if record == nil {
                let binding = try self.mlsClient.applicationSendBinding(cid: groupCid)
                guard request.groupGeneration == nil || (request.groupGeneration! >= 0 && UInt64(request.groupGeneration!) == binding.0) else { throw MlsSendIntentError.conflict }
                let aad = try request.authenticatedAAD()?.encoded() ?? Data()
                let payloadBytes = try JSONEncoder().encode(payload)
                var immutableRequest = request
                immutableRequest.cid = cid
                let envelope = try JSONEncoder.ermis.encode(["message": immutableRequest])
                let scopeBytes = try JSONEncoder().encode([owner, cid.rawValue, groupCid, String(binding.0), binding.1.base64EncodedString(), binding.2])
                let scope = SHA256.hash(data: scopeBytes).map { String(format: "%02x", $0) }.joined()
                let created = MlsSendIntent(version: 1, uuid: request.id.lowercased(), owner: owner,
                    cid: groupCid, scope: scope, groupId: binding.1, generation: binding.0, providerId: binding.2,
                    payload: payloadBytes, aad: aad, originalEnvelope: envelope, phase: .unsealed,
                    ciphertext: nil, epoch: nil, wireEnvelope: nil, revision: 0)
                record = try store.save(created, replacing: nil) { try assertCurrent() }
            }
            guard let original = record else { throw MlsSendIntentError.invalid }
            do {
                let artifact: ApplicationSendArtifact
                if let legacyCipher = request.encryptedData, let epoch = request.mlsEpoch {
                    // Imported pre-journal ciphertext has already crossed the old dispatch path.
                    // Preserve exact bytes and conservatively reconcile; never reseal it.
                    guard epoch >= 0 else { throw MlsSendIntentError.invalid }
                    artifact = ApplicationSendArtifact(ciphertext: Data(legacyCipher), epoch: UInt64(epoch))
                } else {
                    artifact = try self.mlsClient.prepareApplicationSend(original)
                }
                var sealed = original; sealed.phase = .sealed; sealed.revision += 1
                sealed.ciphertext = artifact.ciphertext; sealed.epoch = artifact.epoch
                sealed.nativeSealed = request.encryptedData == nil
                sealed.wireEnvelope = try Self.applicationSendEnvelope(original, artifact: artifact)
                var selected = try store.save(sealed, replacing: original) { try assertCurrent() }
                if request.encryptedData != nil {
                    var imported = selected; imported.phase = .dispatched; imported.revision += 1
                    selected = try store.save(imported, replacing: selected) { try assertCurrent() }
                }
                return selected
            } catch {
                // Leave the original intent recoverable after a native commit/client-save gap.
                // An explicit Retry resumes this UUID and native artifact; no new encryption.
                var failed = original; failed.phase = .failedUnsealed; failed.revision += 1
                _ = try? store.save(failed, replacing: original, assertCurrent: assertCurrent)
                throw error
            }
        }
    }

    private static func applicationSendEnvelope(_ intent: MlsSendIntent, artifact: ApplicationSendArtifact) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: intent.originalEnvelope) as? [String: Any],
              var message = root["message"] as? [String: Any],
              (message["id"] as? String)?.lowercased() == (intent.editMessageId ?? intent.uuid) else { throw MlsSendIntentError.invalid }
        message["mls_ciphertext"] = artifact.ciphertext.base64EncodedString()
        message["mls_epoch"] = artifact.epoch
        message["group_generation"] = intent.generation
        for key in ["text", "attachments", "sticker_url", "old_texts"] { message.removeValue(forKey: key) }
        root["message"] = message
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    func outgoingSessionFence(_ intent: MlsSendIntent) throws -> () throws -> Void {
        try performMlsMutation(cidString: intent.cid) {
            guard try self.mlsClient.sendIntentOwner() == intent.owner else { throw MlsSendIntentError.conflict }
            return try self.captureSendOwnerFence()
        }
    }

    func prepareOutgoingCaptionEdit(_ snapshot: E2eeCaptionEditSnapshot) throws -> MlsSendIntent {
        let destination = try ChannelId(cid: snapshot.cid)
        let groupCid = mlsGroupCid(for: destination).rawValue
        return try performMlsMutation(cidString: groupCid) {
            let owner = try self.mlsClient.sendIntentOwner(), fence = try self.captureSendOwnerFence()
            let store = try self.mlsClient.captionEditIntentStore()
            var record = try store.load(uuid: snapshot.operationId, owner: owner)
            if let existing = record {
                guard existing.editMessageId == snapshot.messageId, existing.cid == groupCid,
                      existing.originalEnvelope == snapshot.originalEnvelope,
                      existing.editBaseCiphertextHash == snapshot.baseCiphertextHash,
                      (try JSONDecoder().decode(E2ePayload.self, from: existing.payload)) == snapshot.payload,
                      existing.aad == snapshot.aad else {
                    throw MlsSendIntentError.conflict
                }
                if existing.ciphertext != nil { return existing }
                if existing.phase == .failedUnsealed {
                    var retry = existing; retry.phase = .unsealed; retry.revision += 1
                    record = try store.save(retry, replacing: existing, assertCurrent: fence)
                }
            }
            if record == nil {
                if let control = try self.installedRecoveryControl(cid: groupCid), control.control.action == .manualInterventionRequired {
                    throw ClientError.Unexpected("mls_manual_intervention_required")
                }
                let binding = try self.mlsClient.applicationSendBinding(cid: groupCid)
                _ = try E2eeArchiveMessageValidator.validate(snapshot.payload, processedAAD: snapshot.aad,
                    messageId: snapshot.messageId, cid: snapshot.cid, groupCid: groupCid)
                let scopeBytes = try JSONEncoder().encode([owner, snapshot.cid, groupCid, String(binding.0), binding.1.base64EncodedString(), binding.2])
                let scope = SHA256.hash(data: scopeBytes).map { String(format: "%02x", $0) }.joined()
                var created = MlsSendIntent(version: 1, uuid: snapshot.operationId, owner: owner,
                    cid: groupCid, scope: scope, groupId: binding.1, generation: binding.0, providerId: binding.2,
                    payload: try JSONEncoder().encode(snapshot.payload), aad: snapshot.aad,
                    originalEnvelope: snapshot.originalEnvelope, phase: .unsealed, ciphertext: nil,
                    epoch: nil, wireEnvelope: nil, revision: 0)
                created.editMessageId = snapshot.messageId; created.editBaseCiphertextHash = snapshot.baseCiphertextHash
                record = try store.save(created, replacing: nil, assertCurrent: fence)
            }
            guard let original = record else { throw MlsSendIntentError.invalid }
            do {
                let artifact = try self.mlsClient.prepareApplicationSend(original)
                var next = original; next.phase = .sealed; next.revision += 1
                next.ciphertext = artifact.ciphertext; next.epoch = artifact.epoch; next.nativeSealed = true
                next.wireEnvelope = try Self.applicationSendEnvelope(original, artifact: artifact)
                return try store.save(next, replacing: original, assertCurrent: fence)
            } catch {
                var failed = original; failed.phase = .failedUnsealed; failed.revision += 1
                _ = try? store.save(failed, replacing: original, assertCurrent: fence)
                throw error
            }
        }
    }

    func validateOutgoingAcceptance(_ intent: MlsSendIntent, message: MessagePayload, destination: ChannelId) throws {
        try performMlsMutation(cidString: intent.cid) {
            guard try self.mlsClient.sendIntentOwner() == intent.owner,
                  message.user.id == self.mlsClient.userId,
                  message.sendingDeviceId == self.mlsClient.currentDeviceId,
                  message.id.lowercased() == (intent.editMessageId ?? intent.uuid),
                  message.encryptedData.map({ Data($0) }) == intent.ciphertext,
                  message.mlsEpoch.map({ $0 >= 0 ? UInt64($0) : UInt64.max }) == intent.epoch,
                  message.groupGeneration >= 0, UInt64(message.groupGeneration) == intent.generation,
                  message.canonicalMessageSequence.map({ $0 > 0 }) == true,
                  message.cid == nil || message.cid == destination else { throw MlsSendIntentError.conflict }
            let root = try JSONSerialization.jsonObject(with: intent.wireEnvelope ?? Data()) as? [String: Any]
            guard let envelope = root?["message"] as? [String: Any],
                  (envelope["parent_id"] as? String) == message.parentId,
                  (envelope["quoted_message_id"] as? String) == message.quotedMessageId,
                  (envelope["forward_cid"] as? String) == message.forwardChannelId?.rawValue,
                  (envelope["forward_message_id"] as? String) == message.forwardMessageId,
                  (envelope["mentioned_all"] as? Bool ?? false) == message.mentionedAll,
                  Set(envelope["mentioned_users"] as? [String] ?? []) == Set(message.mentionedUsers),
                  Set(envelope["e2ee_attachment_ids"] as? [String] ?? []) == Set(message.e2eeAttachmentIds) else {
                throw MlsSendIntentError.conflict
            }
            if let parent = envelope["forward_parent_cid"] as? String {
                guard parent == message.forwardParentCid else { throw MlsSendIntentError.conflict }
            }
            let scope = (try? ChannelId(cid: intent.cid)) ?? self.mlsGroupCid(for: destination)
            self.observeRealtimeKnownMsgSeq(message.canonicalMessageSequence, cid: destination, scope: scope)
        }
    }

    func assertOutgoingOwner(_ intent: MlsSendIntent) throws {
        try performMlsMutation(cidString: intent.cid) {
            guard try self.mlsClient.sendIntentOwner() == intent.owner,
                  let current = try self.mlsClient.outgoingIntentStore(intent).load(uuid: intent.uuid, owner: intent.owner),
                  current.requiresReconcile, current.ciphertext == intent.ciphertext,
                  current.wireEnvelope == intent.wireEnvelope else { throw MlsSendIntentError.conflict }
        }
    }

    func markOutgoingDispatch(_ original: MlsSendIntent) throws -> MlsSendIntent {
        try performMlsMutation(cidString: original.cid) {
            guard try self.mlsClient.sendIntentOwner() == original.owner else { throw MlsSendIntentError.conflict }
            let assertCurrent = try self.captureSendOwnerFence()
            if original.requiresReconcile { return original }
            guard original.phase == .sealed else { throw MlsSendIntentError.terminal }
            var next = original; next.phase = .dispatched; next.revision += 1
            return try self.mlsClient.outgoingIntentStore(original).save(next, replacing: original) {
                try assertCurrent()
            }
        }
    }

    /// Reverts a first-attempt `.dispatched` intent back to `.sealed` ONLY when the transport
    /// failed locally before leaving the device (`isInternetOfflineError`). Never called for
    /// timeouts, dropped connections, 5xx responses, or reconcile attempts.
    func revertOfflineUndispatchedIntent(_ dispatched: MlsSendIntent) throws {
        try performMlsMutation(cidString: dispatched.cid) {
            guard try self.mlsClient.sendIntentOwner() == dispatched.owner else { throw MlsSendIntentError.conflict }
            let assertCurrent = try self.captureSendOwnerFence()
            let store = try self.mlsClient.outgoingIntentStore(dispatched)
            guard let current = try store.load(uuid: dispatched.uuid, owner: dispatched.owner),
                  current == dispatched,
                  current.phase == .dispatched else { return }
            var reverted = current
            reverted.phase = .sealed
            reverted.revision += 1
            _ = try store.save(reverted, replacing: current, allowOfflineRevert: true) {
                try assertCurrent()
            }
        }
    }

    func retryOutgoingSend(uuid: String) throws {
        try performMlsMutation(cidString: "__send_intent__") {
            let owner = try self.mlsClient.sendIntentOwner(), store = try self.mlsClient.sendIntentStore()
            let assertCurrent = try self.captureSendOwnerFence()
            guard let original = try store.load(uuid: uuid.lowercased(), owner: owner) else { return }
            guard original.phase != .accepted, original.phase != .canceled,
                  original.phase != .canceledDispatched else { throw MlsSendIntentError.terminal }
            if original.phase == .failedUnsealed {
                var retry = original; retry.phase = .unsealed; retry.revision += 1
                try store.save(retry, replacing: original) { try assertCurrent() }
            }
        }
    }

    func cancelOutgoingSend(uuid: String, destination: ChannelId) throws -> MlsSendIntent? {
        try performMlsMutation(cidString: "__send_intent__") {
            let owner = try self.mlsClient.sendIntentOwner(), fence = try self.captureSendOwnerFence()
            let store = try self.mlsClient.sendIntentStore()
            guard let original = try store.load(uuid: uuid.lowercased(), owner: owner) else { return nil }
            guard let root = try JSONSerialization.jsonObject(with: original.originalEnvelope) as? [String: Any],
                  let message = root["message"] as? [String: Any],
                  (message["cid"] as? String).map({ $0 == destination.rawValue }) ?? true else { throw MlsSendIntentError.conflict }
            if original.phase == .accepted { return nil }
            if original.phase == .canceled || original.phase == .canceledDispatched { return original }
            var canceled = original
            // A client-unsealed record can already own a committed native ciphertext after
            // process death. Recover exact bytes, persist their retirement hash authority with
            // cancellation, then retire. Never infer native absence from a client phase flag.
            if original.ciphertext == nil, let recovered = try self.mlsClient.recoverApplicationSend(original) {
                canceled.ciphertext = recovered.ciphertext
                canceled.epoch = recovered.epoch
                canceled.wireEnvelope = try Self.applicationSendEnvelope(original, artifact: recovered)
                canceled.nativeSealed = true
            }
            canceled.phase = original.requiresReconcile ? .canceledDispatched : .canceled
            canceled.revision += 1
            try store.save(canceled, replacing: original, assertCurrent: fence)
            if canceled.phase == .canceled { try self.finishOutgoingRetirement(canceled, store: store, assertCurrent: fence) }
            return canceled
        }
    }

    func acceptOutgoingSend(_ original: MlsSendIntent) throws {
        try performMlsMutation(cidString: original.cid) {
            guard try self.mlsClient.sendIntentOwner() == original.owner else { throw MlsSendIntentError.conflict }
            let assertCurrent = try self.captureSendOwnerFence()
            let store = try self.mlsClient.outgoingIntentStore(original)
            guard let current = try store.load(uuid: original.uuid, owner: original.owner),
                  current.ciphertext == original.ciphertext, current.wireEnvelope == original.wireEnvelope else { throw MlsSendIntentError.conflict }
            if current.phase == .accepted && current.nativeRetired { return }
            var accepted = current
            if accepted.phase != .accepted {
                accepted.phase = .accepted; accepted.revision += 1
                try store.save(accepted, replacing: current, assertCurrent: assertCurrent)
            }
            try self.finishOutgoingRetirement(accepted, store: store, assertCurrent: assertCurrent)
            if let group = try? self.mlsClient.loadGroup(with: original.cid) {
                self.mlsClient.captureVerifiedLkgBackup(
                    cid: original.cid,
                    group: group,
                    cursor: nil,
                    trigger: "outbound_commit"
                )
                self.clearPendingLkgCoalescing(for: original.cid)
            }
        }
    }

    @discardableResult
    func recordOutgoingReconcileUnknown(
        _ original: MlsSendIntent,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> MlsSendIntent {
        try performMlsMutation(cidString: original.cid) {
            guard try self.mlsClient.sendIntentOwner() == original.owner else { throw MlsSendIntentError.conflict }
            let assertCurrent = try self.captureSendOwnerFence()
            let store = try self.mlsClient.outgoingIntentStore(original)
            guard let current = try store.load(uuid: original.uuid, owner: original.owner),
                  current.ciphertext == original.ciphertext, current.wireEnvelope == original.wireEnvelope else {
                throw MlsSendIntentError.conflict
            }
            guard current.requiresReconcile else { return current }
            var next = current
            next.reconcileUnknownCount += 1
            if next.reconcileUnknownFirstAtMs == nil {
                next.reconcileUnknownFirstAtMs = nowMs
            }
            next.revision += 1
            return try store.save(next, replacing: current, assertCurrent: assertCurrent)
        }
    }

    @discardableResult
    func markOutgoingReconcileFallbackAttempted(_ original: MlsSendIntent) throws -> MlsSendIntent {
        try performMlsMutation(cidString: original.cid) {
            guard try self.mlsClient.sendIntentOwner() == original.owner else { throw MlsSendIntentError.conflict }
            let assertCurrent = try self.captureSendOwnerFence()
            let store = try self.mlsClient.outgoingIntentStore(original)
            guard let current = try store.load(uuid: original.uuid, owner: original.owner),
                  current.ciphertext == original.ciphertext, current.wireEnvelope == original.wireEnvelope else {
                throw MlsSendIntentError.conflict
            }
            guard current.phase == .dispatched else { throw MlsSendIntentError.terminal }
            if current.reconcileFallbackAttempted { return current }
            var next = current
            next.reconcileFallbackAttempted = true
            next.revision += 1
            return try store.save(next, replacing: current, assertCurrent: assertCurrent)
        }
    }

    /// Retires a `.dispatched` / `.canceledDispatched` intent when the server explicitly proved
    /// non-acceptance via a deterministic preflight rejection (e.g. HTTP 409 `stale_epoch` on
    /// first-attempt `POST /message`, or HTTP 403/404/410), preventing permanent 256-slot
    /// `ermis_send_intents_v1` capacity exhaustion.
    func rejectUndeliveredOutgoingSend(_ original: MlsSendIntent) throws {
        try performMlsMutation(cidString: original.cid) {
            guard try self.mlsClient.sendIntentOwner() == original.owner else { throw MlsSendIntentError.conflict }
            let assertCurrent = try self.captureSendOwnerFence()
            let store = try self.mlsClient.outgoingIntentStore(original)
            guard let current = try store.load(uuid: original.uuid, owner: original.owner),
                  current.ciphertext == original.ciphertext, current.wireEnvelope == original.wireEnvelope else { throw MlsSendIntentError.conflict }
            if current.phase == .accepted { return }
            if current.phase == .canceled && current.nativeRetired { return }
            var canceled = current
            if canceled.phase != .canceled {
                canceled.phase = .canceled
                canceled.revision += 1
                canceled = try store.save(canceled, replacing: current, allowServerRejectionCancel: true, assertCurrent: assertCurrent)
            }
            try self.finishOutgoingRetirement(canceled, store: store, assertCurrent: assertCurrent)
        }
    }

    private func finishOutgoingRetirement(_ terminal: MlsSendIntent, store: MlsSendIntentStore,
                                           assertCurrent: () throws -> Void) throws {
        guard [.accepted, .canceled].contains(terminal.phase) else { throw MlsSendIntentError.terminal }
        if terminal.nativeRetired { return }
        try assertCurrent()
        if terminal.nativeSealed { try mlsClient.retireApplicationSend(terminal) }
        var retired = terminal; retired.nativeRetired = true; retired.revision += 1
        try store.save(retired, replacing: terminal, assertCurrent: assertCurrent)
    }

    private func resumeOutgoingRetirements() {
        do {
            try performMlsMutation(cidString: "__send_retirement__") {
                let owner = try self.mlsClient.sendIntentOwner(), fence = try self.captureSendOwnerFence()
                let store = try self.mlsClient.sendIntentStore()
                for record in try store.pendingRetirements(owner: owner) {
                    do { try self.finishOutgoingRetirement(record, store: store, assertCurrent: fence) }
                    catch { log.warning("mls_send_retirement result=retained_for_next_wake", subsystems: .mls) }
                }
            }
        } catch { log.warning("mls_send_retirement result=owner_or_storage_unavailable", subsystems: .mls) }
    }

    func encryptedMessage(
        _ message: E2ePayload,
        in cid: ChannelId,
        trace: E2eeSendTrace.Context? = nil
    ) throws -> ([UInt8], Int) {
        try encryptedMessage(
            message,
            in: cid,
            authenticatedAAD: nil,
            trace: trace
        )
    }

    func encryptedMessage(
        _ message: E2ePayload,
        aad: E2eeMessageAADV1,
        in cid: ChannelId,
        trace: E2eeSendTrace.Context? = nil
    ) throws -> ([UInt8], Int) {
        try encryptedMessage(
            message,
            in: cid,
            authenticatedAAD: aad.encoded(),
            trace: trace
        )
    }

    private func encryptedMessage(
        _ message: E2ePayload,
        in cid: ChannelId,
        authenticatedAAD: Data?,
        trace: E2eeSendTrace.Context?
    ) throws -> ([UInt8], Int) {
        // Resolve the group cid and encode the payload up front (no MLS state touched),
        // then perform the actual MLS encryption on the shared serial queue so it never
        // runs concurrently with a decrypt/commit on the same group (correctness) and
        // never contends with them on the MLS SQLite store (latency). The operation does
        // no Core Data work, so blocking the caller via `waitUntilFinished` is deadlock-safe.
        let groupCid = mlsGroupCid(for: cid).rawValue
        guard mlsClient.loadPendingGenerationJoin(cid: groupCid)?.candidateFenceVersion != 1 else { throw ClientError("External join outcome pending") }
        let scopedTrace = trace?.scoped(to: groupCid)
        guard message.attachments.isEmpty else { throw E2eeMessageAADError.authenticatedMetadataMismatch }
        if !message.e2eeAttachments.isEmpty {
            guard let authenticatedAAD else { throw E2eeMessageAADError.authenticatedMetadataMismatch }
            let metadata = try E2eeMessageAADV1.decoded(from: authenticatedAAD)
            guard metadata.cid == cid.rawValue, metadata.e2eeGroupId == groupCid else { throw E2eeMessageAADError.authenticatedMetadataMismatch }
            try message.e2eeAttachments.verifyCanonicalAttachmentIds(metadata.attachmentIds)
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(message)
        } catch {
            scopedTrace?.failure(stage: "payload_encode_failed", error: error)
            throw error
        }
        scopedTrace?.info(stage: "payload_encoded", payloadBytes: data.count)

        var result: Result<([UInt8], Int), Error>?
        let enqueuedAt = E2eeSendTrace.nowNanoseconds()
        scopedTrace?.info(stage: "mls_queue_enqueued", payloadBytes: data.count)
        let op = BlockOperation { [weak self] in
            guard let self else {
                let error = ClientError.MlsNoProviderError()
                scopedTrace?.failure(stage: "mls_queue_owner_missing", error: error)
                result = .failure(error)
                return
            }
            scopedTrace?.info(
                stage: "mls_queue_started",
                queueWaitMilliseconds: E2eeSendTrace.elapsedMilliseconds(since: enqueuedAt)
            )
            let loadStartedAt = E2eeSendTrace.nowNanoseconds()
            scopedTrace?.info(stage: "mls_group_load_started")
            let group: Group
            do {
                if let control = try self.installedRecoveryControl(cid: groupCid),
                   control.control.action == .manualInterventionRequired {
                    throw ClientError.Unexpected("mls_manual_intervention_required")
                }
                group = try self.mlsClient.loadGroup(with: groupCid)
            } catch {
                log.debug(
                    "[E2ESendSafety] send_safety=blocked sync_health=\(self.syncHealth(for: groupCid)) reason=group_load",
                    subsystems: .mls
                )
                scopedTrace?.failure(
                    stage: "mls_group_load_failed",
                    error: error,
                    operationMilliseconds: E2eeSendTrace.elapsedMilliseconds(since: loadStartedAt)
                )
                result = .failure(error)
                return
            }
            let epoch = UInt64(group.epoch())
            guard self.canEncrypt(in: group, scopeCid: groupCid) else {
                let error = ClientError.E2eeChannelNotReady(
                    cid: groupCid,
                    state: self.readiness(for: cid)
                )
                scopedTrace?.failure(stage: "send_safety_blocked", error: error)
                result = .failure(error)
                return
            }
            log.debug(
                "[E2ESendSafety] send_safety=allowed sync_health=\(self.syncHealth(for: groupCid))",
                subsystems: .mls
            )
            scopedTrace?.info(
                stage: "mls_group_load_succeeded",
                epoch: epoch,
                operationMilliseconds: E2eeSendTrace.elapsedMilliseconds(since: loadStartedAt)
            )
            do {
                let encryptedData: Data
                if let authenticatedAAD {
                    encryptedData = try self.mlsClient.encrypt(
                        inputData: data,
                        aad: authenticatedAAD,
                        in: group,
                        trace: scopedTrace
                    )
                } else {
                    encryptedData = try self.mlsClient.encrypt(
                        inputData: data,
                        in: group,
                        trace: scopedTrace
                    )
                }
                scopedTrace?.info(
                    stage: "encrypt_succeeded",
                    epoch: epoch,
                    ciphertextBytes: encryptedData.count
                )
                result = .success((encryptedData.uint8Array, Int(epoch)))
            } catch {
                scopedTrace?.failure(stage: "encrypt_failed", error: error)
                result = .failure(error)
            }
        }
        // Sends run ahead of background sync so they aren't blocked by a sync backlog.
        op.queuePriority = .high
        let scheduledOperation = enqueueGroupOperation(op, cidString: groupCid)
        scheduledOperation.waitUntilFinished()
        switch result {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        case .none:
            let error = ClientError.Unexpected("Encryption did not complete.")
            scopedTrace?.failure(stage: "mls_queue_completed_without_result", error: error)
            throw error
        }
    }

    /// Send safety intentionally differs from public readiness: a merged receipt proves that
    /// this exact local provider has the server-accepted external commit, while post-sync is
    /// still allowed to reconcile metadata and historical ciphertext in the background.
    private func canEncrypt(in group: Group, scopeCid: String) -> Bool {
        durableApplyLock.lock()
        let protocolBlocked = blockedDurableScopes.contains(scopeCid)
        durableApplyLock.unlock()
        guard !protocolBlocked,
              let accountId = mlsClient.userId,
              let deviceId = mlsClient.currentDeviceId else {
            log.debug(
                "[E2ESendSafety] send_safety=blocked sync_health=protocol_blocked",
                subsystems: .mls
            )
            return false
        }
        do {
            guard let receipt = try durableInboxStore.localJoinReceiptProof(
                accountId: accountId,
                scopeCid: scopeCid
            ) else { return true } // restored group, no unresolved external join
            let safe = receipt.status == .merged &&
                receipt.requestDeviceId == deviceId &&
                receipt.epoch == UInt64(group.epoch())
            if !safe {
                log.debug(
                    "[E2ESendSafety] send_safety=blocked sync_health=repairing",
                    subsystems: .mls
                )
            }
            return safe
        } catch {
            log.error(
                "[E2ESendSafety] send_safety=blocked receipt_read_failed "
                    + PrivacySafeLogMetadata.errorFields(error),
                subsystems: .mls
            )
            return false
        }
    }

    private func syncHealth(for scopeCid: String) -> String {
        durableApplyLock.lock()
        let protocolBlocked = blockedDurableScopes.contains(scopeCid)
        durableApplyLock.unlock()
        if protocolBlocked { return "protocol_blocked" }
        guard let accountId = mlsClient.userId else { return "repairing" }
        if (try? durableInboxStore.localJoinReceiptProof(
            accountId: accountId,
            scopeCid: scopeCid
        )) != nil {
            return "repairing"
        }
        return "healthy"
    }
    
    /// Serialized exact-candidate bootstrap installation (`B02-IOS-09`):
    /// Verifies live ownership, originating `(userId, deviceId)`, generation 0, absence of
    /// pending membership mutations, exact `expectedGroupId`, pre-merge `expectedRatchetTree`,
    /// and active pending commit BEFORE merging; on idempotent retry after native merge already
    /// persisted (`acceptedAwaitingLocalInstall`), verifies `!hasPendingCommit()` and exact Leaf-0
    /// key continuity against `expectedGroupInfo` so an operational replacement candidate can NEVER
    /// be silently accepted!
    func installAcceptedBootstrapCommit(
        cid: ChannelId,
        expectedGroupId: Data,
        expectedRatchetTree: Data,
        expectedGroupInfo: Data,
        acceptedEpoch: Int,
        expectedUserId: String,
        expectedDeviceId: String,
        verifyOwnership: @escaping () -> Bool
    ) throws -> UInt64 {
        guard !expectedGroupId.isEmpty, !expectedRatchetTree.isEmpty, !expectedGroupInfo.isEmpty else {
            throw ClientError.Unexpected("mls_bootstrap_install_missing_candidate_evidence")
        }
        guard let expectedParsed = MlsGroupInfoTlsInspector.inspect(expectedGroupInfo),
              case let .occupied(expectedLeaf0Enc, expectedLeaf0Sig) = expectedParsed.leaf0 else {
            throw ClientError.Unexpected("mls_bootstrap_install_invalid_expected_group_info")
        }
        return try performMlsMutation(cidString: cid.rawValue) {
            guard verifyOwnership(),
                  self.mlsClient.userId == expectedUserId,
                  (self.mlsClient.currentDeviceId ?? "") == expectedDeviceId else {
                throw ClientError.Unexpected("mls_bootstrap_ownership_lost")
            }
            if let marker = self.mlsClient.loadGenerationMarker(cid: cid.rawValue),
               marker.generation > 0 {
                throw ClientError.Unexpected("mls_bootstrap_install_superseded_generation")
            }
            let store = try self.mlsClient.membershipMutationStore()
            let hasIntent = store.hasIntent(cid: cid.rawValue)
            let hasRecord = (try store.load(cid: cid.rawValue)) != nil
            if hasIntent || hasRecord {
                throw ClientError.Unexpected("mls_bootstrap_install_pending_membership_mutation")
            }
            let group = try self.mlsClient.loadGroup(with: cid.rawValue)
            guard group.groupId() == expectedGroupId else {
                throw ClientError.Unexpected("mls_bootstrap_install_group_id_mismatch")
            }
            let currentEpoch = group.epoch()
            if currentEpoch == 0 {
                guard group.hasPendingCommit() else {
                    throw ClientError.Unexpected("mls_bootstrap_install_missing_pending_commit")
                }
                let actualTree = group.exportRatchetTree().toBytes()
                guard actualTree == expectedRatchetTree else {
                    throw ClientError.Unexpected("mls_bootstrap_install_candidate_mismatch")
                }
                if let hook = self.onBeforeBootstrapMergeSave {
                    try hook(cid)
                }
                try self.mlsClient.mergePendingCommit(in: cid)
                let merged = try self.mlsClient.loadGroup(with: cid.rawValue)
                guard merged.epoch() >= 1,
                      merged.groupId() == expectedGroupId,
                      !merged.hasPendingCommit() else {
                    throw ClientError.Unexpected("mls_bootstrap_install_post_merge_invalid")
                }
                let liveGi = try self.mlsClient.exportGroupInfo(of: merged, withRatchetTree: true)
                guard let liveParsed = MlsGroupInfoTlsInspector.inspect(liveGi),
                      case let .occupied(liveEnc, liveSig) = liveParsed.leaf0,
                      liveEnc == expectedLeaf0Enc,
                      liveSig == expectedLeaf0Sig else {
                    throw ClientError.Unexpected("mls_bootstrap_install_post_merge_leaf_mismatch")
                }
                return merged.epoch()
            } else {
                // Idempotent retry after native merge+save already succeeded (e.g., Core Data
                // persistence failed earlier): reject any unrelated pending membership commit and
                // require exact Leaf-0 key continuity against our staged `expectedGroupInfo`!
                guard !group.hasPendingCommit() else {
                    throw ClientError.Unexpected("mls_bootstrap_install_unrelated_pending_commit")
                }
                let liveGi = try self.mlsClient.exportGroupInfo(of: group, withRatchetTree: true)
                guard let liveParsed = MlsGroupInfoTlsInspector.inspect(liveGi),
                      case let .occupied(liveEnc, liveSig) = liveParsed.leaf0,
                      liveEnc == expectedLeaf0Enc,
                      liveSig == expectedLeaf0Sig else {
                    throw ClientError.Unexpected("mls_bootstrap_install_installed_candidate_mismatch")
                }
                return currentEpoch
            }
        }
    }

    func mergePendingCommit(in cid: ChannelId) throws {
        try performMlsMutation(cidString: cid.rawValue) {
            try self.mlsClient.mergePendingCommit(in: cid)
        }
    }
    
    func clearPendingCommit(in cid: ChannelId) throws {
        try performMlsMutation(cidString: cid.rawValue) {
            try self.mlsClient.clearPendingCommit(in: cid)
        }
    }
    
    func commitPendingProposal(in cid: ChannelId) throws {
        try performMlsMutation(cidString: cid.rawValue) {
            try self.mlsClient.commitPendingProposal(in: cid)
        }
    }
    
    /// Returns `true` when we should skip a welcome message for the given channel.
    /// A welcome is skipped when an operational local group already exists for the
    /// same (or newer) generation. When the local group was evicted/non-operational
    /// (for example after a re-add or duplicate-invite commit removed this device's
    /// older leaf), a same-or-newer epoch Welcome is admitted so the device can
    /// restore operational decryption.
    private func shouldSkipWelcome(cid cidString: String, incomingGeneration: Int = 0, incomingEpoch: Int? = nil) -> Bool {
        if incomingGeneration > 0 {
            let localGeneration = mlsClient.loadGenerationMarker(cid: cidString)?.generation ?? 0
            if localGeneration > UInt64(incomingGeneration) { return true }
            if localGeneration == UInt64(incomingGeneration) {
                guard mlsClient.hasNonOperationalGroup(cid: cidString) else { return true }
                if let incomingEpoch,
                   let localEpoch = (try? mlsClient.loadGroup(with: cidString).epoch()),
                   UInt64(max(0, incomingEpoch)) < localEpoch {
                    return true
                }
                return false
            }
            return false
        }
        guard mlsClient.isGroupLoaded(cid: cidString) else {
            return false
        }
        if mlsClient.hasNonOperationalGroup(cid: cidString) {
            if let incomingEpoch,
               let localEpoch = (try? mlsClient.loadGroup(with: cidString).epoch()),
               UInt64(max(0, incomingEpoch)) < localEpoch {
                return true
            }
            return false
        }
        return true
    }
    
    func clearPendingProposal(in cid: ChannelId) throws {
        try performMlsMutation(cidString: cid.rawValue) {
            try self.mlsClient.clearPendingProposal(in: cid)
        }
    }
    
    public func reset() {
        loginTime = nil
        apiClient.clearServerCapabilitiesCache()
        stopRuntimeOperations()
        do {
            try mlsClient.reset()
        } catch (let error) {
            log.error(
                "[MLS] state=runtime_release_failed \(PrivacySafeLogMetadata.errorFields(error))",
                subsystems: .mls
            )
        }
    }

    func purgeCurrentUserState() throws {
        let currentUserId = mlsClient.userId
        loginTime = nil
        apiClient.clearServerCapabilitiesCache()
        stopRuntimeOperations()
        if let currentUserId {
            var removedCursors = mlsClient.userDefaults.dictionary(forKey: Self.removedCursorKey) ?? [:]
            removedCursors.removeValue(forKey: currentUserId)
            mlsClient.userDefaults.set(removedCursors, forKey: Self.removedCursorKey)
            terminalDeviceUnauthorizedStore.clear(
                userId: currentUserId,
                deviceId: mlsClient.currentDeviceId,
                cid: nil
            )
            mlsBootstrapCoordinator.clearPersisted(userId: currentUserId)
        }
        try performMlsMutation(cidStrings: ["__all_groups__"]) {
            try self.mlsClient.purgeCurrentUserData()
        }
    }

    private func stopRuntimeOperations() {
        historyPageLock.lock(); historyPageSession = UUID(); sessionProgress.invalidate(); lastRequestedHistoryPage = nil; historyPagesInFlight.removeAll(); channelListPreviews.removeAll(); historyPageLock.unlock()
        do { try archiveRecovery?.stop() } catch { log.error("archive_recovery stage=logout_clear_failed", subsystems: .mls) }
        archiveRecovery = nil
        abortSync()
        let schedulerToCancel = unifiedSyncScheduler
        Task { await schedulerToCancel.advanceSessionEpoch(reason: "e2e_runtime_stop") }
        syncLock.lock(); unverifiedLiveSyncScopes.removeAll(); successfulSyncScopes.removeAll(); publishedCompletedSyncScopes.removeAll(); deferredSyncCursors.removeAll(); pendingSyncReadinessScopes.removeAll()
        liveSyncCoverage.removeAll(); scopeSyncDemand.removeAll(); successfulSyncDemand.removeAll(); successfulSyncConnectionEpochs.removeAll(); activeSyncMembershipDates.removeAll()
        needsCatchupScopes.removeAll(); postJoinRewindCursors.removeAll(); externalJoinAcceptanceCursors.removeAll(); inFlightBulkJoinScopes.removeAll()
        wsConnectedDuringCurrentSession = false; wsDisconnectGeneration = 0
        connectionSyncEpoch = 0; postConnectSyncedEpochByScope.removeAll()
        realtimeContiguousMsgSeqByCid.removeAll(); realtimeObservedCidsByScope.removeAll()
        deferredRealtimeScopes.removeAll(); realtimeGapScopes.removeAll(); realtimeGapRetryAttempts.removeAll(); deferredRealtimeMsgSeqByMessageId.removeAll()
        sameEpochLkgRescuedEpochByScope.removeAll()
        syncLock.unlock()
        realtimeGapGate.reset()
        bootstrapQueue.reset()
        keyPackageIdempotency.clear()
        resyncCoordinator.resetAll()
        // B02-IOS-06: Preserve durable staged bootstraps across runtime reset / restart so native
        // pending commits remain reconcilable; clear only in-flight tokens!
        mlsBootstrapCoordinator.clearActiveInFlightOnly()
        terminalDeviceUnauthorizedStore.clearInMemoryOnly()
        syncThrottleQueue.async { [weak self] in
            self?.pendingSyncWorkItem?.cancel(); self?.pendingSyncWorkItem = nil; self?.lastSyncTriggeredAt = nil
            self?.autoHealWorkItem?.cancel(); self?.autoHealWorkItem = nil; self?.autoHealAttempts = 0; self?.autoHealPendingScopes.removeAll()
        }
        readinessLock.lock()
        readinessByCid.removeAll()
        bootstrapCatchupTargetEpochs.removeAll()
        dormantBootstrapScopes.removeAll()
        bootstrapStartedAt.removeAll()
        lastBootstrapConnectionId = nil
        readinessCallbacks.removeAll()
        foregroundProofs.removeAll()
        missingGroupRecoveryAttempted.removeAll()
        activeBootstrapCid = nil
        prioritySyncRequestedCids.removeAll()
        readinessLock.unlock()
        parallelSyncScheduler.setActiveScope(nil)
        retainedReplayLock.lock()
        retainedReplayBlockedCids.removeAll()
        retainedReplayLock.unlock()
        parallelSyncScheduler.cancelAllAndWait()
        mutationExecutor.cancelAllAndWait()
        durableApplyLock.lock()
        blockedDurableScopes.removeAll()
        awaitingWelcomeSyncScopes.removeAll()
        acceptedAuthoritativeGenerations.removeAll()
        enqueuedDurableEvents.removeAll()
        scheduledDurableDrains.removeAll()
        durableDrainWaiters.removeAll()
        pendingLkgDecryptedCountByScope.removeAll()
        pendingLkgCursorByScope.removeAll()
        durableApplyLock.unlock()
    }
    
    static func shouldSkipSelfLeaveDelete(
        joinedAt: Date?,
        memberCreatedAt: Date?,
        isJoinedOrPending: Bool,
        removedAt: Date
    ) -> Bool {
        if let joinedAt, joinedAt > removedAt {
            return true
        }
        return hasNewerActiveMembership(
            memberCreatedAt: memberCreatedAt,
            isJoined: isJoinedOrPending,
            removedAt: removedAt
        )
    }

    /// Retires local MLS state for an HTTP self-leave callback ONLY if a newer membership/Welcome
    /// join has not already superseded [removedAt], preventing late HTTP leave callbacks in rapid
    /// leave -> rejoin loops from wiping the newly joined MLS group.
    @discardableResult
    public func deleteGroupIfNotSuperseded(cid: String, removedAt: Date) throws -> Bool {
        if let channelId = try? ChannelId(cid: cid) {
            var shouldSkip = false
            e2eReadContext.performAndWait {
                let channel = ChannelDTO.load(cid: channelId, context: e2eReadContext)
                let joinedAt = channel?.mlsGroupJoinedAt?.bridgeDate
                let selfMember = channel?.membership.flatMap { member -> MemberDTO? in
                    guard let uid = mlsClient.userId else { return member }
                    return member.user.userId == uid ? member : nil
                } ?? channel?.members.first(where: { $0.user.userId == mlsClient.userId })
                let isJoinedOrPending = selfMember.map {
                    $0.isJoined || $0.channelRoleRaw == MemberRole.pending.rawValue
                } ?? false
                shouldSkip = Self.shouldSkipSelfLeaveDelete(
                    joinedAt: joinedAt,
                    memberCreatedAt: selfMember?.memberCreatedAt?.bridgeDate,
                    isJoinedOrPending: isJoinedOrPending,
                    removedAt: removedAt
                )
            }
            if shouldSkip {
                return false
            }
        }
        try deleteGroup(cid: cid)
        return true
    }

    public func deleteGroup(cid: String) throws {
        try performMlsMutation(cidString: cid) {
            try self.mlsClient.deleteGroup(cid: cid)
        }
        clearPendingLkgCoalescing(for: cid)
        clearRealtimeState(forCids: [cid], scope: cid)
        // Advance (do NOT clear) the cursor so a later re-add/re-invite won't replay the
        // old Welcome (already-consumed KeyPackage → NoMatchingKeyPackage). See
        // `advanceE2eSyncCursor`.
        advanceE2eSyncCursor(for: cid)
    }

    public func deleteGroups(cids: [String]) throws {
        try performMlsMutation(cidStrings: Set(cids)) {
            for cid in cids {
                if self.mlsClient.isGroupLoaded(cid: cid) || self.mlsClient.hasRetiredLegacyBinding(cid: cid) {
                    try self.mlsClient.deleteGroup(cid: cid)
                }
                self.advanceE2eSyncCursor(for: cid)
            }
        }
        clearRealtimeState(forCids: Set(cids), scope: nil)
    }

    // MARK: - Decryption

    /// The single decryption gate for all message sources (WebSocket, API, NSE).
    ///
    /// Enqueues work onto `MlsMutationExecutor` so MLS `processMessage` is
    /// never called concurrently. Inside the queue the database is consulted first;
    /// if another operation has already written the cache the MLS call is skipped.
    ///
    /// - Parameters:
    ///   - messageId: The ID of the message to decrypt.
    ///   - encryptedData: The raw MLS ciphertext bytes stored on the message.
    ///   - cid: The channel the message belongs to (used to look up the MLS group).
    ///   - completion: Called with the decrypted `E2ePayload` or an error.
    ///                 Always invoked, even on cache hits.
    func decryptMessagePayload(
        messageId: MessageId,
        encryptedData: Data,
        cid: ChannelId,
        receiveSource: E2eeAttachmentReceiveSource = .directDecrypt,
        expectedEnvelope: E2eeReceivedMessageEnvelope? = nil,
        completion: ((_ result: Result<E2ePayload, Error>) -> Void)? = nil
    ) {
        // A latest-message preview or realtime event can arrive ahead of older ciphertexts.
        // Consuming its ratchet key here discards skipped keys before ordered scope replay.
        // Display callers may read bound cache; only the durable scope owner consumes MLS.
        let groupCid = mlsGroupCid(for: cid).rawValue
        let assertOwner = captureRetainedHistoryOwner()
        let publishCached: () -> Void = { [weak self] in
            guard let self else { return }
            do {
                try assertOwner()
                if try self.boundDisplayPayload(messageId: messageId, encryptedData: encryptedData,
                                               expectedEnvelope: expectedEnvelope) == nil,
                   let accountId = self.mlsClient.userId,
                   let retained = try self.durableInboxStore.skippedCaptionUpdate(accountId: accountId,
                       scopeCid: groupCid, messageId: messageId, ciphertext: encryptedData),
                   case .messageUpdated(let update) = retained.event,
                   update.message.groupGeneration == self.groupGeneration(for: cid) {
                    try assertOwner()
                    try self.reDecryptUpdatedMessageSync(messageId: messageId, encryptedData: encryptedData,
                        cid: cid, receiveSource: .scopeSync, expectedEnvelope: update.message.e2eeReceivedEnvelope)
                    try assertOwner()
                    try self.durableInboxStore.markSkippedCaptionUpdateRepaired(accountId: accountId,
                        scopeCid: groupCid, envelope: retained)
                }
                guard let payload = try self.boundDisplayPayload(
                    messageId: messageId, encryptedData: encryptedData, expectedEnvelope: expectedEnvelope
                ) else {
                    completion?(.failure(ClientError.Unexpected("Message is waiting for encrypted history sync.")))
                    return
                }
                self.e2eeAttachmentReceiveCoordinator.hydratePreviews(
                    payload: payload, messageId: messageId, cid: cid, source: receiveSource
                )
                completion?(.success(payload))
            } catch {
                completion?(.failure(error))
            }
        }
        let op = BlockOperation { [weak self] in
            guard let self else { return }
            do {
                try assertOwner()
                if try self.boundDisplayPayload(messageId: messageId, encryptedData: encryptedData,
                                               expectedEnvelope: expectedEnvelope) != nil {
                    publishCached()
                    return
                }
            } catch {
                completion?(.failure(error))
                return
            }
            var historicalGeneration: Int?
            let currentGeneration = self.groupGeneration(for: cid)
            self.e2eReadContext.performAndWait {
                if let row = self.e2eReadContext.message(id: messageId), row.encryptedData == encryptedData,
                   row.mlsGroupGeneration < currentGeneration {
                    historicalGeneration = Int(row.mlsGroupGeneration)
                }
            }
            if let generation = historicalGeneration {
                do { completion?(.success(try self.retainedHistoricalPayload(messageId: messageId,
                    encryptedData: encryptedData, cid: cid, generation: generation, expectedEnvelope: expectedEnvelope))) }
                catch { completion?(.failure(error)) }
                return
            }
            // A commit's pending-message sweep is already inside scope catch-up. Its ordered
            // application events will publish the cache; do not recursively start another scan.
            guard receiveSource != .scopeSync else { publishCached(); return }
            self.runSync(forCidStrings: [groupCid]) { [weak self] in
                self?.enqueueGroupOperation(BlockOperation(block: publishCached), cidString: groupCid)
            }
        }
        op.queuePriority = .high
        enqueueGroupOperation(op, cidString: groupCid)
    }

    private func captureRetainedHistoryOwner() -> () throws -> Void {
        let user = mlsClient.userId, device = mlsClient.currentDeviceId
        let provider = mlsClient.provider, identity = mlsClient.identity
        return { [weak self] in
            guard let self, user != nil, self.mlsClient.userId == user,
                  self.mlsClient.currentDeviceId == device, self.mlsClient.provider === provider,
                  self.mlsClient.identity === identity else { throw ClientError.Unexpected("Historical MLS owner changed.") }
        }
    }

    /// Local read of a retained generation; caller is on the existing mutation executor.
    private func retainedHistoricalPayload(messageId: MessageId, encryptedData: Data, cid: ChannelId,
        generation: Int, expectedEnvelope: E2eeReceivedMessageEnvelope? = nil) throws -> E2ePayload {
        let assertOwner = captureRetainedHistoryOwner(); try assertOwner()
        if let cached = try boundDisplayPayload(messageId: messageId, encryptedData: encryptedData, expectedEnvelope: expectedEnvelope) { try assertOwner(); return cached }
        guard generation >= 0 else { throw ClientError.Unexpected("Invalid historical MLS generation.") }
        let processed = try mlsClient.processRetainedHistoricalApplication(data: encryptedData,
            cid: mlsGroupCid(for: cid).rawValue, generation: UInt64(generation))
        let payload = try validatedPayload(processed.payload, processedAAD: processed.aad,
            messageId: messageId, cid: cid, expectedEnvelope: expectedEnvelope)
        let hash = Data(SHA256.hash(data: encryptedData)); try assertOwner()
        try database.writeAndWait { session in
            try assertOwner()
            try session.saveMessageDecrypt(payload: payload, messageId: messageId, ciphertextHash: hash)
            session.message(id: messageId)?.text = payload.text
        }
        e2eeAttachmentReceiveCoordinator.hydratePreviews(payload: payload, messageId: messageId, cid: cid, source: .directDecrypt)
        return payload
    }

    private func boundDisplayPayload(
        messageId: MessageId,
        encryptedData: Data,
        expectedEnvelope: E2eeReceivedMessageEnvelope?
    ) throws -> E2ePayload? {
        var payload: E2ePayload?
        let hash = Data(SHA256.hash(data: encryptedData))
        let context = e2eReadContext
        context.performAndWait {
            guard let row = MessageDecryptDTO.load(messageId: messageId, context: context),
                  row.ciphertextHash == hash else { return }
            payload = try? row.asPayload()
        }
        if let payload { try validateCachedPayload(payload, expectedEnvelope: expectedEnvelope) }
        return payload
    }

    /// Decrypts an encrypted `ChatMessage`, using the cached decrypted payload when available.
    ///
    /// Routes through `decryptMessagePayload` so the serial queue is always respected,
    /// regardless of which source triggered the call.
    ///
    /// - Parameters:
    ///   - message: The `ChatMessage` to decrypt. Must have `encryptedData` set.
    ///   - completion: Called with the updated `ChatMessage` or an error.
    func decryptMessage(
        _ message: ChatMessage,
        completion: @escaping (Result<ChatMessage, Error>) -> Void
    ) {

        log.debug("[MLS] Current message epoch: \(message.mlsEpoch)", subsystems: .mls)
        // Fast path: already cached on the model (loaded from DB at fetch time).
        if let cached = message.decryptedMessage {
            var updated = message
            updated.text = cached.text
            updated.stickerUrl = cached.stickerUrl
            if let cid = message.cid {
                e2eeAttachmentReceiveCoordinator.hydratePreviews(
                    payload: cached,
                    messageId: message.id,
                    cid: cid,
                    source: .cachedModel
                )
            }
            completion(.success(updated))
            return
        }

        guard let encryptedData = message.encryptedData else {
            completion(.failure(ClientError.Unexpected("Message has no encrypted data.")))
            log.error("Failed to decrypted message: no encrypted data", subsystems: .mls)
            return
        }
        guard let cid = message.cid else {
            completion(.failure(ClientError.Unexpected("Message has no channel id for decryption.")))
            log.error("Failed to decrypted message: no channel id", subsystems: .mls)
            return
        }
        let currentGeneration = groupGeneration(for: cid)
        let messageGeneration = message.mlsGroupGeneration ?? 0
        guard messageGeneration <= currentGeneration, messageGeneration >= 0 else {
            completion(.failure(ClientError.Unexpected("Message belongs to a future MLS group generation.")))
            return
        }
        if messageGeneration < currentGeneration {
            let owner = mlsClient.userId, provider = mlsClient.provider, identity = mlsClient.identity, device = mlsClient.currentDeviceId
            let op = BlockOperation { [weak self] in
                guard let self, self.mlsClient.userId == owner, self.mlsClient.provider === provider, self.mlsClient.identity === identity, self.mlsClient.currentDeviceId == device else { completion(.failure(ClientError.Unexpected("Historical MLS owner changed."))); return }
                do {
                    let payload: E2ePayload
                    if let cached = try self.boundDisplayPayload(messageId: message.id, encryptedData: encryptedData, expectedEnvelope: nil) {
                        payload = cached
                    } else {
                        let processed = try self.mlsClient.processRetainedHistoricalApplication(data: encryptedData,
                            cid: self.mlsGroupCid(for: cid).rawValue, generation: UInt64(messageGeneration))
                        payload = try self.validatedPayload(processed.payload, processedAAD: processed.aad,
                            messageId: message.id, cid: cid, expectedEnvelope: nil)
                        let hash = Data(SHA256.hash(data: encryptedData))
                        try self.database.writeAndWait { session in
                            guard self.mlsClient.userId == owner, self.mlsClient.provider === provider, self.mlsClient.identity === identity, self.mlsClient.currentDeviceId == device else { throw ClientError.Unexpected("Historical MLS owner changed.") }
                            try session.saveMessageDecrypt(payload: payload, messageId: message.id, ciphertextHash: hash)
                            session.message(id: message.id)?.text = payload.text
                        }
                    }
                    var updated = message; updated.text = payload.text; updated.stickerUrl = payload.stickerUrl; updated.decryptedMessage = payload
                    self.e2eeAttachmentReceiveCoordinator.hydratePreviews(payload: payload, messageId: message.id, cid: cid, source: .directDecrypt)
                    completion(.success(updated))
                } catch { completion(.failure(error)) }
            }
            op.queuePriority = .high
            enqueueGroupOperation(op, cidString: mlsGroupCid(for: cid).rawValue)
            return
        }

        decryptMessagePayload(
            messageId: message.id,
            encryptedData: encryptedData,
            cid: cid,
            receiveSource: .directDecrypt
        ) { result in
            switch result {
            case .success(let payload):
                var updated = message
                updated.text = payload.text
                updated.stickerUrl = payload.stickerUrl
                updated.decryptedMessage = payload
                completion(.success(updated))
            case .failure(let error):
                completion(.failure(error))
                log.error(
                    "[MLS] state=message_decrypt_failed \(PrivacySafeLogMetadata.errorFields(error))",
                    subsystems: .mls
                )
            }
        }
    }
}

enum E2eeSelfHealingPolicy {
    static let autoHealBackoffSeconds: [TimeInterval] = [3, 10, 30]
    static let foregroundAutoHealBackoffSeconds: [TimeInterval] = [1.5, 5, 15]

    static func isTerminalApplicationDecryptError(
        _ error: Error,
        localEpoch: Int64? = nil,
        incomingEpoch: Int64? = nil
    ) -> Bool {
        if let mlsError = error as? MlsError {
            switch mlsError {
            case .MessageAlreadyConsumed,
                 .TooDistantInThePast,
                 .NoPastEpochData,
                 .CannotDecryptOwnMessage:
                return true
            case .TooDistantInTheFuture:
                return false
            case .WrongEpoch:
                if let localEpoch, let incomingEpoch, incomingEpoch >= 0 {
                    return localEpoch > incomingEpoch
                }
                return false
            case .InvalidMessage,
                 .CryptoError,
                 .DeserializationError,
                 .AeadDecryptionError:
                if let localEpoch, let incomingEpoch, incomingEpoch >= 0, localEpoch > incomingEpoch {
                    return true
                }
                return false
            default:
                break
            }
        }
        let text = String(describing: error)
        return text.contains("TooDistantInThePast")
            || text.contains("NoPastEpochData")
            || text.contains("EpochTooOld")
            || text.contains("epoch too far in the past")
            || text.contains("Generation is too old")
            || text.contains("CannotDecryptOwnMessage")
            || text.contains("Cannot decrypt own")
            || text.contains("requested secret was deleted")
            || text.contains("forward secrecy")
    }

    static func shouldAutoHealReadiness(_ state: E2eeChannelReadiness?) -> Bool {
        guard let state else { return false }
        return state == .needsRetry || state == .infrastructureRetryable
    }

    static func nextAutoHealDelay(attemptsCompleted: Int, isForeground: Bool = false) -> TimeInterval? {
        let schedule = isForeground ? foregroundAutoHealBackoffSeconds : autoHealBackoffSeconds
        guard attemptsCompleted >= 0, attemptsCompleted < schedule.count else {
            return nil
        }
        return schedule[attemptsCompleted]
    }

    static func shouldEscalateAutoHeal(attemptNumber: Int) -> Bool {
        attemptNumber >= 2
    }

    static func shouldEscalateManualRetry(
        _ state: E2eeChannelReadiness?,
        manualInterventionRequired: Bool = false,
        userInitiatedRetry: Bool = false
    ) -> Bool {
        guard !manualInterventionRequired, let state else { return false }
        switch state {
        case .needsRetry, .infrastructureRetryable, .failed, .waitingForRepair:
            return true
        case .degradedNeedsUserRetry:
            return userInitiatedRetry
        case .ready, .recovered, .historyIncomplete, .manualInterventionRequired,
             .clientUpgradeRequired, .restoring, .syncing, .joining, .rebootstrapping:
            return false
        }
    }
}

/// Symmetric mobile `/message/reconcile` HTTP 503 `message_delivery_unknown` self-healing
/// policy (`SH-MOBILE-RECONCILE-503`), matching Web `SH-WEB-04` and Android `MlsReconcile503Policy`.
enum E2eeReconcile503Policy {
    static let fallbackCountThreshold = 3
    static let fallbackElapsedThresholdMs: Int64 = 120_000
    static let terminalUnknownCap = 5
    static let terminalPostFallbackElapsedMs: Int64 = 600_000

    static func isReconcileDeliveryUnknown503(_ error: Error) -> Bool {
        if E2eeMessageEpochStaleRejection.parse(error) != nil { return false }
        let apiError: ErmisApiError?
        if let direct = error as? ErmisApiError {
            apiError = direct
        } else if let clientError = error as? ClientError {
            apiError = clientError.underlyingError as? ErmisApiError
        } else {
            apiError = nil
        }
        if apiError?.httpStatusCode == 503 { return true }
        let desc = String(describing: error).lowercased()
        return desc.contains("message_delivery_unknown") || desc.contains("message delivery unknown")
    }

    static func hasConfirmedUnknownThreshold(_ intent: MlsSendIntent, nowMs: Int64) -> Bool {
        if intent.reconcileUnknownCount >= fallbackCountThreshold { return true }
        guard let firstAt = intent.reconcileUnknownFirstAtMs else { return false }
        return intent.reconcileUnknownCount >= 2 && (nowMs - firstAt) >= fallbackElapsedThresholdMs
    }

    static func shouldRetireCanceledAfterUnknown(_ intent: MlsSendIntent, nowMs: Int64) -> Bool {
        intent.phase == .canceledDispatched && hasConfirmedUnknownThreshold(intent, nowMs: nowMs)
    }

    static func shouldAttemptIdempotentFallback(_ intent: MlsSendIntent, nowMs: Int64, isOnline: Bool) -> Bool {
        isOnline
            && intent.phase == .dispatched
            && !intent.reconcileFallbackAttempted
            && hasConfirmedUnknownThreshold(intent, nowMs: nowMs)
    }

    static func shouldRetireExhausted(_ intent: MlsSendIntent, nowMs: Int64) -> Bool {
        guard intent.reconcileFallbackAttempted else { return false }
        if intent.reconcileUnknownCount >= terminalUnknownCap { return true }
        guard let firstAt = intent.reconcileUnknownFirstAtMs else { return false }
        return (nowMs - firstAt) >= terminalPostFallbackElapsedMs
    }
}

// MARK: - B07 Unified Sync Scheduler & #12-audit Integration

extension E2eRepository {
    static func canonicalCursorKey(for cursors: [String: ScopeSyncCursorPayload]) -> String {
        guard !cursors.isEmpty else { return "" }
        return cursors.keys.sorted().map { key in
            let c = cursors[key]!
            return "\(key)=\(c.createdAt)#\(c.eventId)"
        }.joined(separator: ";")
    }

    func isForegroundScope(_ scopeCid: String) -> Bool {
        readinessLock.lock()
        defer { readinessLock.unlock() }
        return activeBootstrapCid == scopeCid || prioritySyncRequestedCids.contains(scopeCid)
    }

    func isScopeMarkedNeedsCatchup(_ scopeCid: String) -> Bool {
        syncLock.lock()
        defer { syncLock.unlock() }
        return needsCatchupScopes.contains(scopeCid)
    }

    func markScopeNeedsCatchup(_ scopeCid: String, rewindCursor: ScopeSyncCursorPayload? = nil) {
        syncLock.lock()
        needsCatchupScopes.insert(scopeCid)
        if let rewindCursor {
            if let existing = postJoinRewindCursors[scopeCid] {
                if existing.isStrictlyAfter(rewindCursor) {
                    postJoinRewindCursors[scopeCid] = rewindCursor
                }
            } else {
                postJoinRewindCursors[scopeCid] = rewindCursor
            }
        }
        syncLock.unlock()
    }

    func isWebSocketCurrentlyConnected() -> Bool {
        syncLock.lock()
        defer { syncLock.unlock() }
        return wsConnectedDuringCurrentSession
    }

    func currentWsDisconnectGeneration() -> UInt64 {
        syncLock.lock()
        defer { syncLock.unlock() }
        return wsDisconnectGeneration
    }

    func setWebSocketConnectedForAudit(_ connected: Bool) {
        syncLock.lock()
        if connected {
            wsConnectedDuringCurrentSession = true
        } else {
            if wsConnectedDuringCurrentSession {
                wsDisconnectGeneration &+= 1
            }
            wsConnectedDuringCurrentSession = false
            if !inFlightBulkJoinScopes.isEmpty {
                needsCatchupScopes.formUnion(inFlightBulkJoinScopes)
            }
        }
        syncLock.unlock()
    }

    func beginBulkBackgroundJoinTracking(for cid: ChannelId) -> (wsConnectedAtStart: Bool, wsDisconnectGenAtStart: UInt64) {
        let scope = mlsGroupCid(for: cid).rawValue
        syncLock.lock()
        defer { syncLock.unlock() }
        inFlightBulkJoinScopes.insert(scope)
        return (wsConnectedDuringCurrentSession, wsDisconnectGeneration)
    }

    func endBulkBackgroundJoinTracking(for cid: ChannelId) {
        let scope = mlsGroupCid(for: cid).rawValue
        syncLock.lock()
        inFlightBulkJoinScopes.remove(scope)
        syncLock.unlock()
    }

    /// Cancels all pending/in-flight sync state on session boundary transitions
    /// (logout, disconnect, account switch, or WS `4003` unauthorized close).
    func cancelSyncForSessionBoundary(reason: String) {
        abortSync()
        let scheduler = unifiedSyncScheduler
        Task { await scheduler.advanceSessionEpoch(reason: reason) }
    }

    /// `#12-audit` Scenario 3: Schedules an immediate epoch-gap sync via `UnifiedSyncScheduler`
    /// at `P1` (foreground) or `P2` (background) before decrypting an `epoch N+2` WS event.
    func scheduleEpochGapSync(cid: ChannelId, isForeground: Bool) {
        let scope = mlsGroupCid(for: cid)
        if unifiedSyncSchedulerEnabled {
            let scheduler = unifiedSyncScheduler
            let targetPriority: SyncPriority = isForeground ? .p1High : .p2Normal
            Task { await scheduler.promotePendingScope(cid: scope.rawValue, to: targetPriority) }
        }
        if isForeground {
            readinessLock.lock()
            prioritySyncRequestedCids.insert(scope.rawValue)
            readinessLock.unlock()
        }
        let trigger: SyncTelemetryTrigger = isForeground ? .channelOpen : .channelGap
        performE2eChannelSync(cid: scope, telemetryTrigger: trigger)
    }

    /// `#12-audit`: Evaluates `PostJoinSyncAuditPolicy` for all `post_external_join` call sites
    /// (including all 6 `ChannelUpdater` bootstrap/enable sites and background bulk External Joins).
    ///
    /// - When skipping is permitted (bulk background join + non-foreground + non-historical +
    ///   not retired-admitted rejoin + WS connected throughout + valid server `acceptance_cursor`):
    ///   persists the server-anchored safe cursor, sets `needs_catchup = true`, and skips the
    ///   immediate HTTP sync until foreground open (`P1`) or drift/epoch-gap escalation.
    /// - Otherwise marks `needs_catchup = true` and schedules catch-up sync via `UnifiedSyncScheduler`.
    @discardableResult
    func schedulePostExternalJoinSync(
        cid: ChannelId,
        isForeground: Bool? = nil,
        isBulkBackgroundJoin: Bool = false,
        isHistorical: Bool = false,
        isRetiredAdmittedRejoin: Bool = false,
        wsConnectedAtStart: Bool? = nil,
        wsDisconnectGenAtStart: UInt64? = nil,
        acceptanceCursor: ExternalJoinAcceptanceCursorPayload? = nil,
        completion: (() -> Void)? = nil
    ) -> PostJoinSyncDecision {
        let scope = mlsGroupCid(for: cid)
        let scopeRaw = scope.rawValue
        let resolvedForeground = isForeground ?? isForegroundScope(scopeRaw)

        syncLock.lock()
        let wsConnectedNow = wsConnectedDuringCurrentSession
        let currentDisconnectGen = wsDisconnectGeneration
        let storedAcceptanceCursor = acceptanceCursor ?? externalJoinAcceptanceCursors[scopeRaw]
        let alreadyFlaggedMidBulk = needsCatchupScopes.contains(scopeRaw)
        syncLock.unlock()

        let connectedStart = wsConnectedAtStart ?? wsConnectedNow
        let disconnectedDuring = (wsDisconnectGenAtStart.map { $0 != currentDisconnectGen } ?? false)
            || (isBulkBackgroundJoin && !wsConnectedNow)
            || (isBulkBackgroundJoin && alreadyFlaggedMidBulk && !connectedStart)

        let decision = PostJoinSyncAuditPolicy.evaluateSkipBackgroundPostJoinSync(
            PostJoinSyncEligibilityInput(
                cid: scopeRaw,
                isBulkBackgroundJoin: isBulkBackgroundJoin,
                isForeground: resolvedForeground,
                isHistorical: isHistorical,
                isRetiredAdmittedRejoin: isRetiredAdmittedRejoin,
                isWebSocketConnectedAtJoinStart: connectedStart,
                isWebSocketConnectedAtJoinComplete: wsConnectedNow,
                webSocketDisconnectedDuringJoin: disconnectedDuring,
                acceptanceCursor: storedAcceptanceCursor
            )
        )

        var membershipCursor: ScopeSyncCursorPayload?
        var existingSavedCursor: ScopeSyncCursorPayload?
        e2eReadContext.performAndWait {
            if let dto = ChannelDTO.load(cid: scope, context: e2eReadContext),
               let memberCreatedAt = dto.membership?.memberCreatedAt {
                membershipCursor = Self.cursor(
                    fromMilliseconds: Int64(memberCreatedAt.timeIntervalSince1970 * 1000)
                )
            }
        }
        if let accountId = mlsClient.userId {
            existingSavedCursor = try? durableInboxStore.fetchCursor(accountId: accountId, scopeCid: scopeRaw)
        }
        let safeCursor = PostJoinSyncAuditPolicy.computeSafePostJoinCursor(
            acceptanceCursor: storedAcceptanceCursor,
            membershipCursor: membershipCursor,
            existingSavedCursor: existingSavedCursor
        )

        // Always mark `needs_catchup = true`; cleared ONLY after durable `e2ee_scope_sync` succeeds.
        markScopeNeedsCatchup(scopeRaw, rewindCursor: safeCursor)

        if decision.shouldSkipImmediateSync {
            completion?()
            return decision
        }

        if resolvedForeground {
            readinessLock.lock()
            prioritySyncRequestedCids.insert(scopeRaw)
            readinessLock.unlock()
            if unifiedSyncSchedulerEnabled {
                let scheduler = unifiedSyncScheduler
                Task { await scheduler.promotePendingScope(cid: scopeRaw, to: decision.recommendedPriority) }
            }
        }

        if let completion {
            performE2eChannelSync(cid: scope, telemetryTrigger: .postExternalJoin, completion: completion)
        } else {
            performE2eChannelSync(cid: scope, telemetryTrigger: .postExternalJoin)
        }
        return decision
    }

    /// `#12-audit` Scenario 4: Cross-checks local MLS epoch & saved cursor against `/sync` or
    /// channel metadata (`channel.mls_epoch`, `last_message_at`) to detect outbox delivery delay
    /// exceeding the `2s` overlap window, rewinds safely within membership bounds, marks
    /// `needs_catchup = true`, and schedules catch-up sync via `UnifiedSyncScheduler`.
    @discardableResult
    func reconcileChannelMetadataDrift(
        cid: ChannelId,
        serverMlsEpoch: Int?,
        serverLastMessageAt: Date?,
        isForeground: Bool? = nil,
        completion: (() -> Void)? = nil
    ) -> MetadataDriftAction {
        let scope = mlsGroupCid(for: cid)
        let scopeRaw = scope.rawValue
        guard let group = try? mlsClient.loadGroup(with: scopeRaw) else {
            completion?()
            return .inSync
        }
        let localEpoch = group.epoch()
        let resolvedForeground = isForeground ?? isForegroundScope(scopeRaw)

        var membershipCursor: ScopeSyncCursorPayload?
        e2eReadContext.performAndWait {
            if let dto = ChannelDTO.load(cid: scope, context: e2eReadContext),
               let memberCreatedAt = dto.membership?.memberCreatedAt {
                membershipCursor = Self.cursor(
                    fromMilliseconds: Int64(memberCreatedAt.timeIntervalSince1970 * 1000)
                )
            }
        }
        let savedCursor: ScopeSyncCursorPayload? = mlsClient.userId.flatMap {
            try? durableInboxStore.fetchCursor(accountId: $0, scopeCid: scopeRaw)
        } ?? e2eSyncCursor(for: scopeRaw)

        syncLock.lock()
        let acceptanceCursor = externalJoinAcceptanceCursors[scopeRaw]
        syncLock.unlock()

        let serverEpochU64 = serverMlsEpoch.flatMap { $0 >= 0 ? UInt64($0) : nil }
        let action = PostJoinSyncAuditPolicy.evaluateMetadataDrift(
            localEpoch: localEpoch,
            serverMlsEpoch: serverEpochU64,
            savedCursor: savedCursor,
            serverLastMessageAt: serverLastMessageAt,
            membershipCursor: membershipCursor,
            acceptanceCursor: acceptanceCursor,
            isForeground: resolvedForeground
        )

        switch action {
        case .inSync:
            completion?()
            return .inSync
        case .needsCatchup(let priority, let rewindCursor):
            markScopeNeedsCatchup(scopeRaw, rewindCursor: rewindCursor)
            if unifiedSyncSchedulerEnabled {
                let scheduler = unifiedSyncScheduler
                Task { await scheduler.promotePendingScope(cid: scopeRaw, to: priority) }
            }
            let trigger: SyncTelemetryTrigger = resolvedForeground ? .channelOpen : .channelGap
            if let completion {
                performE2eChannelSync(cid: scope, telemetryTrigger: trigger, completion: completion)
            } else {
                performE2eChannelSync(cid: scope, telemetryTrigger: trigger)
            }
            return action
        }
    }

    /// Lightweight metadata drift sweep after channel-list saves for already-synced or
    /// `needs_catchup` E2EE channels (`#12-audit` Scenario 4).
    func reconcileChannelMetadataDrift(channels: [ChannelPayload]) {
        guard !channels.isEmpty else { return }
        for payload in channels where payload.channel.mlsEnabled {
            let scope = mlsGroupCid(for: payload.channel.cid)
            let scopeRaw = scope.rawValue
            syncLock.lock()
            let eligible = needsCatchupScopes.contains(scopeRaw) || liveSyncCoverage[scopeRaw] != nil
            syncLock.unlock()
            guard eligible else { continue }
            let serverEpoch = payload.channel.mlsEpoch
            let lastMessageAt = payload.messages.map(\.createdAt).max() ?? payload.channel.lastMessageAt
            _ = reconcileChannelMetadataDrift(
                cid: scope,
                serverMlsEpoch: serverEpoch,
                serverLastMessageAt: lastMessageAt
            )
        }
    }

    /// Coordinated `.channelSync` (`GET /channels/{type}/{id}/sync`) routed through
    /// `UnifiedSyncScheduler` with its own isolated channel cursor lane (never merged with
    /// `global_sync` or `e2ee_scope_sync`).
    func performChannelMlsSync(
        cid: ChannelId,
        cursorKey: String = "",
        trigger: SyncTelemetryTrigger = .channelGap,
        isForeground: Bool? = nil,
        completion: @escaping (Result<MlsSyncPayload, Error>) -> Void
    ) {
        let endpoint = Endpoint<MlsSyncPayload>.syncMls(cid: cid)
        guard unifiedSyncSchedulerEnabled else {
            apiClient.request(endpoint: endpoint, completion: completion)
            return
        }
        let resolvedForeground = isForeground ?? isForegroundScope(cid.rawValue)
        let request = SyncJobRequest(
            syncKind: .channelSync,
            trigger: trigger,
            priority: UnifiedSyncScheduler.priority(for: trigger, isForeground: resolvedForeground),
            scopes: [cid.rawValue],
            cursorKey: cursorKey,
            batchable: false,
            isForeground: resolvedForeground
        )
        let scheduler = unifiedSyncScheduler
        Task { [weak self] in
            guard let self else {
                completion(.failure(UnifiedSyncSchedulerError.sessionCancelled(reason: "deallocated", epoch: 0)))
                return
            }
            do {
                let outcome = try await scheduler.schedule(request) { _ in
                    let payload: MlsSyncPayload = try await withCheckedThrowingContinuation { cont in
                        self.apiClient.request(endpoint: endpoint) { res in
                            cont.resume(with: res)
                        }
                    }
                    return SyncExecutionResult(
                        returnedEvents: 0,
                        httpStatus: 200,
                        hasMore: false,
                        payload: AnySendableBox(payload)
                    )
                }
                if let payload = outcome.payload?.typed(as: MlsSyncPayload.self) {
                    completion(.success(payload))
                } else {
                    completion(.failure(ClientError.Unexpected("missing_channel_sync_payload")))
                }
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// Coordinated `.e2eeScopeSync` (`GET /v1/e2ee/channels/{type}/{id}/sync`) routed through
    /// `UnifiedSyncScheduler` with its own isolated E2EE cursor lane and `has_more` pagination
    /// re-submission back through the scheduler.
    func performE2eeSingleChannelSync(
        cid: ChannelId,
        since: Int64,
        limit: Int = 100,
        trigger: SyncTelemetryTrigger = .channelGap,
        isForeground: Bool? = nil,
        completion: @escaping (Result<E2eChannelSyncPayload, Error>) -> Void
    ) {
        let endpoint = Endpoint<E2eChannelSyncPayload>.e2eChannelSync(cid: cid, since: since, limit: limit)
        guard unifiedSyncSchedulerEnabled else {
            apiClient.request(endpoint: endpoint, completion: completion)
            return
        }
        let resolvedForeground = isForeground ?? isForegroundScope(cid.rawValue)
        let request = SyncJobRequest(
            syncKind: .e2eeScopeSync,
            trigger: trigger,
            priority: UnifiedSyncScheduler.priority(for: trigger, isForeground: resolvedForeground),
            scopes: [cid.rawValue],
            cursorKey: "since:\(since):limit:\(limit)",
            batchable: false,
            isForeground: resolvedForeground
        )
        let scheduler = unifiedSyncScheduler
        Task { [weak self] in
            guard let self else {
                completion(.failure(UnifiedSyncSchedulerError.sessionCancelled(reason: "deallocated", epoch: 0)))
                return
            }
            do {
                let outcome = try await scheduler.schedule(request) { ctx in
                    let pageSince: Int64 = {
                        if ctx.cursorKey.hasPrefix("since:"),
                           let raw = ctx.cursorKey.split(separator: ":").dropFirst().first,
                           let parsed = Int64(raw) {
                            return parsed
                        }
                        return since
                    }()
                    let pageEndpoint = Endpoint<E2eChannelSyncPayload>.e2eChannelSync(
                        cid: cid,
                        since: pageSince,
                        limit: limit
                    )
                    let payload: E2eChannelSyncPayload = try await withCheckedThrowingContinuation { cont in
                        self.apiClient.request(endpoint: pageEndpoint) { res in
                            cont.resume(with: res)
                        }
                    }
                    return SyncExecutionResult(
                        returnedEvents: payload.events.count,
                        httpStatus: 200,
                        hasMore: false,
                        payload: AnySendableBox(payload)
                    )
                }
                if let payload = outcome.payload?.typed(as: E2eChannelSyncPayload.self) {
                    completion(.success(payload))
                } else {
                    completion(.failure(ClientError.Unexpected("missing_e2ee_channel_sync_payload")))
                }
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// Rule 8: Promotes an unready foreground E2EE channel's `GroupInfo -> ExternalJoin -> ScopeSync`
    /// readiness chain onto a `P0` Reserved Foreground Slot.
    func promoteChannelReadinessToP0(
        cid: ChannelId,
        trigger: SyncTelemetryTrigger = .sendBlocked,
        readinessChain: @escaping @Sendable () async throws -> Void
    ) async throws {
        let scope = mlsGroupCid(for: cid).rawValue
        readinessLock.lock()
        activeBootstrapCid = scope
        prioritySyncRequestedCids.insert(scope)
        readinessLock.unlock()
        parallelSyncScheduler.setActiveScope(scope)

        guard unifiedSyncSchedulerEnabled else {
            try await readinessChain()
            return
        }
        _ = try await unifiedSyncScheduler.promoteChannelReadiness(
            cid: scope,
            trigger: trigger,
            syncKind: .e2eeScopeSync
        ) { _ in
            try await readinessChain()
            return SyncExecutionResult(returnedEvents: 0, httpStatus: 200)
        }
    }

    // MARK: - DEC084 Batch External Join Integration (B08)

    /// Strict 14-field canonical `rejected_receipt` validator (`B08`), verifying every identity
    /// field and explicit `event_id == nil` & `acceptance_context == nil` before candidate retirement.
    static func validateBatchExternalJoinRejectedReceipt(
        _ receipt: BatchExternalJoinRejectedReceiptPayload?,
        expectedOperationId: String,
        expectedCid: String,
        expectedGeneration: UInt64,
        expectedEpoch: UInt64,
        expectedGroupId: Data?,
        expectedCommitSha256: String,
        expectedGroupInfoSha256: String
    ) -> Bool {
        BatchExternalJoinReceiptValidator.validateRejected(
            receipt: receipt,
            expectedOperationId: expectedOperationId,
            expectedCid: expectedCid,
            expectedGeneration: expectedGeneration,
            expectedEpoch: expectedEpoch,
            expectedGroupId: expectedGroupId,
            expectedCommitSha256: expectedCommitSha256,
            expectedGroupInfoSha256: expectedGroupInfoSha256
        )
    }

    /// Runs the B08 `BatchExternalJoinCoordinator` over `cids` using live `APIClient`,
    /// `MlsClient`, `E2eeDurableInboxStore`, `UnifiedSyncScheduler`, `#12-audit` post-join safety,
    /// and `CP05_5` telemetry.
    func batchExternalJoinChannels(
        cids: [ChannelId],
        explicitForegroundCids: Set<String> = [],
        requiresActiveMemberRecovery: Bool = false,
        autoSelectTopForeground: Bool = true
    ) async -> BatchExternalJoinRunReport {
        let descriptors = buildBatchExternalJoinDescriptors(
            for: cids,
            explicitForegroundCids: explicitForegroundCids,
            requiresActiveMemberRecovery: requiresActiveMemberRecovery
        )
        let transport = LiveBatchExternalJoinTransport(repository: self)
        let storage = LiveBatchExternalJoinStorageAdapter(repository: self)
        let coordinator = BatchExternalJoinCoordinator(
            config: batchExternalJoinConfig,
            transport: transport,
            storage: storage,
            scheduler: unifiedSyncScheduler,
            telemetry: syncStartupTelemetry
        )
        return await coordinator.execute(
            channels: descriptors,
            explicitForegroundCids: explicitForegroundCids,
            autoSelectTopForeground: autoSelectTopForeground
        )
    }

    private func partitionBatchExternalJoinCandidates(
        _ candidates: [ChannelId]
    ) -> (batchEligible: [ChannelId], singleLegacy: [ChannelId]) {
        guard let accountId = mlsClient.userId else { return ([], candidates) }
        var batchEligible: [ChannelId] = []
        var singleLegacy: [ChannelId] = []
        for cid in candidates {
            let raw = cid.rawValue
            let alreadyLoaded = mlsClient.isGroupLoaded(cid: raw)
            let hasPendingJoin = mlsClient.loadPendingGenerationJoin(cid: raw) != nil
            let hasRebootstrap = loadMlsRebootstrapCheckpoint(cid: raw) != nil
            let hasReceipt = hasLocalJoinReceipt(for: raw)
            let hasPendingDurableEvents = ((try? durableInboxStore.loadPendingPrefix(
                accountId: accountId,
                scopeCid: raw,
                limit: 1
            ).isEmpty) == false)
            let needsWelcomeFirst = bootstrapQueue.needsInvitationSync(cid)
                || membershipMayHaveBeenAcceptedOffline(cid, accountId: accountId)
            let isDeviceUnauthorized = isTerminalDeviceUnauthorized(cid: raw)
            let isResyncDegraded = resyncCoordinator.isDegradedNeedsUserRetry(cid: raw)
            let controlBlocked = (try? installedRecoveryControl(cid: raw))?.control.action == .manualInterventionRequired

            if alreadyLoaded || hasPendingJoin || hasRebootstrap || hasReceipt
                || hasPendingDurableEvents || needsWelcomeFirst
                || isDeviceUnauthorized || isResyncDegraded || controlBlocked {
                singleLegacy.append(cid)
            } else {
                batchEligible.append(cid)
            }
        }
        return (batchEligible, singleLegacy)
    }

    private func buildBatchExternalJoinDescriptors(
        for cids: [ChannelId],
        explicitForegroundCids: Set<String>,
        requiresActiveMemberRecovery: Bool
    ) -> [BatchExternalJoinChannelDescriptor] {
        var metadataByCid: [String: (parentCid: String?, isGatedTopic: Bool, memberCount: Int64)] = [:]
        e2eReadContext.performAndWait {
            let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
            request.predicate = NSPredicate(format: "cid IN %@", cids.map(\.rawValue))
            for row in (try? e2eReadContext.fetch(request)) ?? [] {
                let isTopic = row.typeRawValue == ChannelType.topic.rawValue || row.parentcid != nil
                metadataByCid[row.cid] = (
                    parentCid: row.parentcid,
                    isGatedTopic: isTopic && (row.gate?.boolValue ?? isTopic),
                    memberCount: row.memberCount
                )
            }
        }

        return cids.enumerated().map { index, cid in
            let meta = metadataByCid[cid.rawValue]
            let estimatedGiBytes: Int? = meta.flatMap { info -> Int? in
                guard info.memberCount > 0 else { return nil }
                // Conservative MLS ratchet tree estimate (~220 bytes/member + 2 KiB header).
                return Int(min(Int64(512 * 1024), 2_048 + info.memberCount * 220))
            }
            return BatchExternalJoinChannelDescriptor(
                cid: cid,
                projectId: cid.projectId,
                parentCid: meta?.parentCid,
                isGatedTopic: meta?.isGatedTopic ?? (cid.type == .topic),
                isForeground: explicitForegroundCids.contains(cid.rawValue),
                sortRank: index,
                estimatedGroupInfoBytes: estimatedGiBytes,
                requiresActiveMemberRecovery: requiresActiveMemberRecovery,
                replaceRetainedGroup: false
            )
        }
    }

    private func settleBatchExternalJoinBootstrapOutcomes(
        _ cids: [ChannelId],
        report: BatchExternalJoinRunReport,
        owner: UUID
    ) {
        guard sessionProgress.owns(owner) else { return }
        for cid in cids {
            let raw = cid.rawValue
            let outcome = report.outcomesByCid[raw]
            switch outcome {
            case .accepted, .alreadyLoaded, .fellBackToSingle:
                let state = bootstrapCompletionState(for: cid)
                setReadiness(state, for: raw)
                if [.ready, .recovered, .historyIncomplete].contains(state) {
                    syncStartupTelemetry?.markStartupMilestone(.firstChannelReady)
                }
            case .cooldownDeferred:
                finishBootstrap(cid: cid, state: .infrastructureRetryable, advanceQueue: false)
            case .degradedNeedsUserRetry:
                finishBootstrap(cid: cid, state: .degradedNeedsUserRetry, advanceQueue: false)
            case .failedNonRetryable:
                finishBootstrap(cid: cid, state: .failed, advanceQueue: false)
            case .failedRetryExhausted, .failedTamperedReceipt, .failedTransportOrStorage:
                finishBootstrap(cid: cid, state: .infrastructureRetryable, advanceQueue: false)
            case .cancelled, .none:
                break
            }
        }
    }

    // MARK: - Live Batch External Join Storage & Transport Bridges

    private struct LivePreparedCandidateBox {
        let externalJoinResult: ExternalJoinResult
        let frozenMarker: MlsClient.GroupGenerationMarker
        let accountId: String
        let requestDeviceId: String
        let identityOwner: Identity?
        let commitHash: Data
    }

    private final class LiveBatchExternalJoinTransport: BatchExternalJoinTransport, @unchecked Sendable {
        private weak var repository: E2eRepository?

        init(repository: E2eRepository) {
            self.repository = repository
        }

        func fetchServerCapabilities() async -> ServerCapabilitiesPayload {
            guard let repository else { return .fallback }
            return await withCheckedContinuation { continuation in
                repository.apiClient.fetchServerCapabilities { payload in
                    continuation.resume(returning: payload)
                }
            }
        }

        func fetchGroupInfoBatch(_ body: BatchGetGroupInfoRequestBody) async throws -> BatchGetGroupInfoResponseBody {
            guard let repository else {
                throw UnifiedSyncSchedulerError.sessionCancelled(reason: "deallocated", epoch: 0)
            }
            return try await withCheckedThrowingContinuation { continuation in
                repository.apiClient.request(endpoint: .batchGetGroupInfo(body: body)) { result in
                    continuation.resume(with: result)
                }
            }
        }

        func submitBatchExternalJoin(_ body: BatchExternalJoinRequestBody) async throws -> BatchExternalJoinResponseBody {
            guard let repository else {
                throw UnifiedSyncSchedulerError.sessionCancelled(reason: "deallocated", epoch: 0)
            }
            return try await withCheckedThrowingContinuation { continuation in
                repository.apiClient.request(endpoint: .batchExternalJoin(body: body)) { result in
                    continuation.resume(with: result)
                }
            }
        }

        func fetchExternalJoinReceiptsBatch(
            _ body: BatchExternalJoinReceiptsRequestBody
        ) async throws -> BatchExternalJoinReceiptsResponseBody {
            guard let repository else {
                throw UnifiedSyncSchedulerError.sessionCancelled(reason: "deallocated", epoch: 0)
            }
            return try await withCheckedThrowingContinuation { continuation in
                repository.apiClient.request(endpoint: .batchExternalJoinReceipts(body: body)) { result in
                    continuation.resume(with: result)
                }
            }
        }

        func reconcileSingleExternalJoinReceipt(
            candidate: BatchExternalJoinPreparedCandidate
        ) async throws -> BatchExternalJoinSingleReceiptOutcome {
            guard let repository else {
                throw UnifiedSyncSchedulerError.sessionCancelled(reason: "deallocated", epoch: 0)
            }
            let cid = candidate.descriptor.cid
            let endpoint = Endpoint<AtomicJoinReceipt>(
                path: .mlsControl("v1/e2ee/channels/\(cid.apiPath)/external_join/operations/\(candidate.operationId)"),
                method: .get,
                needDeviceId: true
            )
            let receipt: AtomicJoinReceipt = try await withCheckedThrowingContinuation { continuation in
                repository.apiClient.request(endpoint: endpoint) { result in
                    continuation.resume(with: result)
                }
            }
            if receipt.state == "outcome_unknown" {
                return .outcomeUnknown
            }
            guard receipt.version == 1,
                  receipt.operation_id.lowercased() == candidate.operationId,
                  receipt.cid == cid.rawValue,
                  receipt.group_generation == candidate.groupGeneration,
                  receipt.epoch == candidate.epoch,
                  receipt.commit_sha256 == candidate.commitSha256,
                  receipt.group_info_sha256 == candidate.groupInfoSha256,
                  E2eRepository.matchesExpectedExternalJoinGroupId(
                    receipt.group_id,
                    expectedGroupId: candidate.expectedGroupIdForReceipt
                  ) else {
                return .failed("single_receipt_mismatch")
            }
            if receipt.state == "rejected",
               receipt.rejection_reason == BatchExternalJoinReceiptValidator.canonicalHeadConflictReason,
               receipt.rejected_at != nil {
                return .rejectedHeadConflict
            }
            guard receipt.state == "accepted",
                  (receipt.delivery_pending ?? false) == false,
                  let eventId = receipt.event_id,
                  !eventId.isEmpty,
                  UUID(uuidString: eventId) != nil,
                  eventId.lowercased() != E2eRepository.zeroEventId else {
                return .failed("single_receipt_unknown_state")
            }
            return .accepted(
                validation: ValidatedInlineExternalJoinAcceptance(
                    eventId: eventId,
                    initialCursor: receipt.initialCursor
                ),
                acceptanceCursor: nil
            )
        }

        func fallbackSingleExternalJoin(
            descriptor: BatchExternalJoinChannelDescriptor,
            isForeground: Bool
        ) async throws {
            guard let repository else {
                throw UnifiedSyncSchedulerError.sessionCancelled(reason: "deallocated", epoch: 0)
            }
            let tracking = isForeground
                ? (wsConnectedAtStart: repository.isWebSocketCurrentlyConnected(),
                   wsDisconnectGenAtStart: repository.currentWsDisconnectGeneration())
                : repository.beginBulkBackgroundJoinTracking(for: descriptor.cid)
            defer {
                if !isForeground {
                    repository.endBulkBackgroundJoinTracking(for: descriptor.cid)
                }
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                repository.externalJoinChannel(
                    cid: descriptor.cid,
                    requiresActiveMemberRecovery: descriptor.requiresActiveMemberRecovery,
                    replaceRetainedGroup: descriptor.replaceRetainedGroup
                ) { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
            // Route post-join sync cleanly through #12-audit + UnifiedSyncScheduler.
            _ = repository.schedulePostExternalJoinSync(
                cid: descriptor.cid,
                isForeground: isForeground,
                isBulkBackgroundJoin: !isForeground,
                wsConnectedAtStart: tracking.wsConnectedAtStart,
                wsDisconnectGenAtStart: tracking.wsDisconnectGenAtStart
            )
        }
    }

    func makeBatchExternalJoinStorageAdapter() -> BatchExternalJoinStorageAdapter {
        LiveBatchExternalJoinStorageAdapter(repository: self)
    }

    private final class LiveBatchExternalJoinStorageAdapter: BatchExternalJoinStorageAdapter, @unchecked Sendable {
        private weak var repository: E2eRepository?

        init(repository: E2eRepository) {
            self.repository = repository
        }

        func installedGeneration(for cid: ChannelId) async -> Int {
            repository?.groupGeneration(for: cid) ?? 0
        }

        func isGroupAlreadyLoaded(cid: ChannelId) async -> Bool {
            guard let repository else { return false }
            return repository.mlsClient.isGroupLoaded(cid: cid.rawValue)
                && !repository.mlsClient.hasNonOperationalGroup(cid: cid.rawValue)
        }

        func prepareCandidate(
            descriptor: BatchExternalJoinChannelDescriptor,
            groupInfo: BatchGroupInfoItemResult
        ) async throws -> BatchExternalJoinPreparedCandidate? {
            guard let repository else {
                throw UnifiedSyncSchedulerError.sessionCancelled(reason: "deallocated", epoch: 0)
            }
            guard let accountId = repository.mlsClient.userId,
                  let requestDeviceId = repository.mlsClient.currentDeviceId else {
                throw ClientError.Unexpected("External join requires an authenticated MLS device.")
            }
            guard let rawGi = groupInfo.groupInfo, !rawGi.isEmpty,
                  let groupGen = groupInfo.groupGeneration else {
                throw ClientError.Unexpected("Invalid batch GroupInfo payload.")
            }

            let cid = descriptor.cid
            let identityOwner = repository.mlsClient.identity
            let expectedGroupId = groupInfo.groupId.map { Data($0) }
            let operationId = UUID().uuidString.lowercased()

            return try repository.performMlsMutation(cidString: cid.rawValue) { () -> BatchExternalJoinPreparedCandidate? in
                guard repository.mlsClient.userId == accountId,
                      repository.mlsClient.currentDeviceId == requestDeviceId,
                      repository.mlsClient.identity === identityOwner else {
                    throw ClientError.Unexpected("External join owner changed")
                }
                if descriptor.replaceRetainedGroup {
                    guard descriptor.requiresActiveMemberRecovery,
                          let retained = try? repository.mlsClient.loadGroup(with: cid.rawValue),
                          let giEpoch = groupInfo.epoch,
                          (repository.hasRetainedReplayBlock(cid.rawValue) && retained.epoch() < giEpoch)
                            || (repository.mlsClient.hasNonOperationalGroup(cid: cid.rawValue) && retained.epoch() <= giEpoch) else {
                        throw ClientError.Unexpected("Retained recovery is not authorized.")
                    }
                } else if repository.mlsClient.isGroupLoaded(cid: cid.rawValue) {
                    return nil
                }
                let joinResult = try repository.mlsClient.externalJoinIsolated(
                    cid: cid.rawValue,
                    generation: groupGen,
                    groupInfo: Data(rawGi),
                    expectedGroupId: expectedGroupId
                )
                let targetEpoch = joinResult.group.epoch()
                let inlineGi = try repository.mlsClient.exportGroupInfo(of: joinResult.group)
                let commitHash = Data(SHA256.hash(data: joinResult.commit))

                guard var marker = repository.mlsClient.loadPendingGenerationJoin(cid: cid.rawValue) else {
                    throw ClientError.Unexpected("Isolated external join checkpoint required")
                }
                let requestBody = ExternalJoinRequestBody(
                    commit: joinResult.commit,
                    epoch: Int(targetEpoch),
                    groupInfo: inlineGi,
                    operationId: operationId,
                    groupGeneration: Int(groupGen),
                    groupId: expectedGroupId,
                    projectId: descriptor.projectId,
                    isResync: joinResult.isResync
                )
                marker.externalJoinBody = try JSONEncoder.ermis.encode(requestBody)
                try repository.mlsClient.savePendingGenerationJoin(marker)

                try repository.durableInboxStore.prepareLocalJoinReceipt(
                    accountId: accountId,
                    scopeCid: cid.rawValue,
                    epoch: targetEpoch,
                    commitHash: commitHash,
                    requestDeviceId: requestDeviceId
                )

                let box = LivePreparedCandidateBox(
                    externalJoinResult: joinResult,
                    frozenMarker: marker,
                    accountId: accountId,
                    requestDeviceId: requestDeviceId,
                    identityOwner: identityOwner,
                    commitHash: commitHash
                )
                return BatchExternalJoinPreparedCandidate(
                    descriptor: descriptor,
                    operationId: operationId,
                    epoch: targetEpoch,
                    groupGeneration: groupGen,
                    groupId: expectedGroupId,
                    commit: joinResult.commit,
                    groupInfo: inlineGi,
                    isResync: joinResult.isResync,
                    removedOwnLeafIndex: joinResult.removedOwnLeafIndex,
                    storageContext: AnySendableBox(box)
                )
            }
        }

        func commitAcceptedCandidate(
            candidate: BatchExternalJoinPreparedCandidate,
            validation: E2eRepository.ValidatedInlineExternalJoinAcceptance,
            acceptanceCursor: ExternalJoinAcceptanceCursorPayload?,
            isForeground: Bool,
            wsConnectedAtStart: Bool,
            wsDisconnectGenAtStart: UInt64
        ) async throws {
            guard let repository else {
                throw UnifiedSyncSchedulerError.sessionCancelled(reason: "deallocated", epoch: 0)
            }
            guard let box = candidate.storageContext?.typed(as: LivePreparedCandidateBox.self) else {
                throw ClientError.Unexpected("Missing batch external join candidate context")
            }
            let cid = candidate.descriptor.cid

            if try repository.durableInboxStore.localJoinReceiptProof(
                accountId: box.accountId,
                scopeCid: cid.rawValue
            )?.status != .merged {
                try repository.durableInboxStore.markLocalJoinServerAccepted(
                    accountId: box.accountId,
                    scopeCid: cid.rawValue
                )
            }

            let epoch: UInt64 = try repository.performMlsMutation(cidString: cid.rawValue) {
                guard repository.mlsClient.userId == box.accountId,
                      repository.mlsClient.currentDeviceId == box.requestDeviceId,
                      repository.mlsClient.identity === box.identityOwner else {
                    throw ClientError("External join owner changed")
                }
                try repository.mlsClient.assertExternalJoinCandidateCurrent(cid: cid.rawValue)
                if box.externalJoinResult.group.hasPendingCommit() {
                    try repository.mlsClient.mergePendingCommit(in: cid)
                }
                let group = box.externalJoinResult.group
                try repository.mlsClient.activateExternalJoinCandidate(
                    cid: cid.rawValue,
                    expected: box.frozenMarker,
                    group: group
                )
                return group.epoch()
            }

            try repository.durableInboxStore.markLocalJoinMerged(
                accountId: box.accountId,
                scopeCid: cid.rawValue,
                firstDecryptableEpoch: epoch
            )
            try repository.performMlsMutation(cidString: cid.rawValue) {
                try repository.mlsClient.finishExternalJoinCandidate(
                    cid: cid.rawValue,
                    expected: box.frozenMarker
                )
            }
            let retainedWelcome = try repository.durableInboxStore.hasNoMatchingKeyPackageJoinPrerequisite(
                accountId: box.accountId,
                scopeCid: cid.rawValue
            )
            try repository.durableInboxStore.clearNoMatchingKeyPackageJoinPrerequisite(
                accountId: box.accountId,
                scopeCid: cid.rawValue
            )

            if !retainedWelcome, repository.isPristineJoinBase(box.frozenMarker),
               let cursor = validation.initialCursor,
               let owner = repository.bootstrapOwnerStamp(),
               repository.mlsClient.userId == box.accountId,
               repository.mlsClient.currentDeviceId == box.requestDeviceId,
               repository.mlsClient.identity === box.identityOwner,
               let marker = repository.mlsClient.loadGenerationMarker(cid: cid.rawValue) {
                let hint = InitialJoinSyncAnchor(
                    owner: owner,
                    cid: cid.rawValue,
                    deviceId: box.requestDeviceId,
                    commitHash: box.commitHash,
                    epoch: epoch,
                    marker: marker,
                    cursor: cursor
                )
                if let bytes = try? JSONEncoder().encode(hint) {
                    try? repository.mlsClient.writeRecoveryCheckpoint(
                        bytes,
                        key: repository.initialJoinSyncKey(cid.rawValue, owner: owner)
                    )
                }
            }

            repository.normalizeHistoricalApplications(cid: cid)
            if candidate.descriptor.replaceRetainedGroup || candidate.isResync {
                repository.setRetainedReplayBlock(cid.rawValue, blocked: false)
                repository.reDecryptPendingMessages(in: cid, trigger: "retained_recovery")
            }
            repository.syncLock.lock()
            repository.recentlyExternalJoinedScopes.insert(cid.rawValue)
            if let acceptanceCursor, acceptanceCursor.overlapAnchorCursor() != nil {
                repository.externalJoinAcceptanceCursors[cid.rawValue] = acceptanceCursor
            }
            repository.syncLock.unlock()

            // #12-audit: Always run canonical post-join eligibility & safe server cursor anchor!
            _ = repository.schedulePostExternalJoinSync(
                cid: cid,
                isForeground: isForeground,
                isBulkBackgroundJoin: !isForeground,
                wsConnectedAtStart: wsConnectedAtStart,
                wsDisconnectGenAtStart: wsDisconnectGenAtStart,
                acceptanceCursor: acceptanceCursor
            )
        }

        func retireRejectedCandidate(candidate: BatchExternalJoinPreparedCandidate) async throws {
            guard let repository else {
                throw UnifiedSyncSchedulerError.sessionCancelled(reason: "deallocated", epoch: 0)
            }
            guard let box = candidate.storageContext?.typed(as: LivePreparedCandidateBox.self) else {
                throw ClientError.Unexpected("Missing batch external join candidate context")
            }
            let cid = candidate.descriptor.cid
            try repository.performMlsMutation(cidString: cid.rawValue) {
                guard repository.mlsClient.userId == box.accountId,
                      repository.mlsClient.currentDeviceId == box.requestDeviceId,
                      repository.mlsClient.identity === box.identityOwner,
                      repository.mlsClient.loadPendingGenerationJoin(cid: cid.rawValue) == box.frozenMarker else {
                    throw ClientError.Unexpected("External join rejection owner changed")
                }
                try repository.durableInboxStore.discardLocalJoinReceipt(
                    accountId: box.accountId,
                    scopeCid: cid.rawValue,
                    expected: .init(
                        commitHash: box.commitHash,
                        epoch: box.frozenMarker.epoch,
                        requestDeviceId: box.requestDeviceId,
                        status: .prepared
                    )
                )
                guard repository.mlsClient.removePendingGenerationJoin(
                    cid: cid.rawValue,
                    expected: box.frozenMarker
                ) else {
                    throw ClientError("External join rejection retirement failed")
                }
            }
        }

        func discardUncommittedCandidate(candidate: BatchExternalJoinPreparedCandidate) async {
            try? await retireRejectedCandidate(candidate: candidate)
        }

        func beginBulkBackgroundJoinTracking(
            cids: [ChannelId]
        ) async -> (wsConnectedAtStart: Bool, wsDisconnectGenAtStart: UInt64) {
            guard let repository else { return (false, 0) }
            var first: (wsConnectedAtStart: Bool, wsDisconnectGenAtStart: UInt64)?
            for cid in cids {
                let tracking = repository.beginBulkBackgroundJoinTracking(for: cid)
                if first == nil { first = tracking }
            }
            return first ?? (repository.isWebSocketCurrentlyConnected(), repository.currentWsDisconnectGeneration())
        }

        func endBulkBackgroundJoinTracking(cids: [ChannelId]) async {
            guard let repository else { return }
            for cid in cids {
                repository.endBulkBackgroundJoinTracking(for: cid)
            }
        }

        func preflightResync(
            for cid: ChannelId,
            isResyncRequested: Bool
        ) async -> MlsExternalCommitResyncPreflight {
            guard let repository else { return .allowed(currentAttempts: 0) }
            guard isResyncRequested || repository.resyncCoordinator.hasActiveRestriction(cid: cid.rawValue) else {
                return .allowed(currentAttempts: 0)
            }
            let result = repository.resyncCoordinator.preflight(
                cid: cid.rawValue,
                endpoint: "batch",
                isLostResponseRecovery: false
            )
            if case .degradedNeedsUserRetry = result {
                repository.setReadiness(.degradedNeedsUserRetry, for: cid.rawValue)
            }
            return result
        }

        func acquireResyncSubmissionSlot(
            candidate: BatchExternalJoinPreparedCandidate
        ) async -> MlsExternalCommitResyncSubmissionGate {
            guard let repository else { return .allowed(attemptCount: 0) }
            let gate = repository.resyncCoordinator.acquireSubmissionSlot(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                endpoint: "batch"
            )
            if case .degradedNeedsUserRetry = gate {
                repository.setReadiness(.degradedNeedsUserRetry, for: candidate.descriptor.cid.rawValue)
            }
            return gate
        }

        func recordResyncStarted(candidate: BatchExternalJoinPreparedCandidate) async {
            guard let repository else { return }
            repository.resyncCoordinator.recordResyncStarted(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                endpoint: "batch"
            )
        }

        func recordResyncCooldownExceeded(
            candidate: BatchExternalJoinPreparedCandidate,
            retryAfterSeconds: UInt64
        ) async -> MlsExternalCommitResyncRecordResult {
            guard let repository else {
                return MlsExternalCommitResyncRecordResult(
                    attemptCount: 1,
                    isDegradedNeedsUserRetry: false,
                    retryAfterSeconds: retryAfterSeconds
                )
            }
            let recorded = repository.resyncCoordinator.recordCooldownExceeded(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                retryAfterSeconds: retryAfterSeconds,
                consumeAttempt: false,
                endpoint: "batch"
            )
            if recorded.isDegradedNeedsUserRetry {
                repository.setReadiness(.degradedNeedsUserRetry, for: candidate.descriptor.cid.rawValue)
            }
            return recorded
        }

        func recordResyncAttemptRejected(
            candidate: BatchExternalJoinPreparedCandidate,
            reason: String
        ) async -> MlsExternalCommitResyncRecordResult {
            guard let repository else {
                return MlsExternalCommitResyncRecordResult(
                    attemptCount: 1,
                    isDegradedNeedsUserRetry: false,
                    retryAfterSeconds: nil
                )
            }
            _ = reason
            let recorded = repository.resyncCoordinator.recordFailure(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                consumeAttempt: false,
                endpoint: "batch"
            )
            if recorded.isDegradedNeedsUserRetry {
                repository.setReadiness(.degradedNeedsUserRetry, for: candidate.descriptor.cid.rawValue)
            }
            return recorded
        }

        func finalizeFailedResyncSubmission(
            candidate: BatchExternalJoinPreparedCandidate
        ) async -> MlsExternalCommitResyncRecordResult {
            guard let repository else {
                return MlsExternalCommitResyncRecordResult(
                    attemptCount: 0,
                    isDegradedNeedsUserRetry: false,
                    retryAfterSeconds: nil
                )
            }
            let recorded = repository.resyncCoordinator.recordFailure(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                consumeAttempt: false,
                endpoint: "batch"
            )
            if recorded.isDegradedNeedsUserRetry {
                repository.setReadiness(.degradedNeedsUserRetry, for: candidate.descriptor.cid.rawValue)
            }
            return recorded
        }

        func recordResyncAccepted(candidate: BatchExternalJoinPreparedCandidate) async {
            guard let repository else { return }
            repository.resyncCoordinator.recordSuccess(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                endpoint: "batch"
            )
        }

        func recordResyncLostResponseRecovered(candidate: BatchExternalJoinPreparedCandidate) async {
            guard let repository else { return }
            repository.resyncCoordinator.recordLostResponseRecovered(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                endpoint: "batch"
            )
        }
    }
}
