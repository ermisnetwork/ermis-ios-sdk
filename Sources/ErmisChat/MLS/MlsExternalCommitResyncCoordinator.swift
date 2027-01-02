//
// Copyright 2026 Ermis Inc.
//

import CryptoKit
import Foundation

// MARK: - Structured Resync Telemetry (Zero PII / Zero Secrets)

/// Lifecycle status emitted for External Commit Resync operations (`B09`).
public enum MlsExternalCommitResyncStatus: String, Codable, Equatable, Sendable {
    case started
    case accepted
    case lostResponseRecovered = "lost_response_recovered"
    case cooldownDeferred = "cooldown_deferred"
    case retryFailed = "retry_failed"
    case degradedNeedsUserRetry = "degraded_needs_user_retry"
    case budgetReset = "budget_reset"
}

/// Privacy-safe structured telemetry event for External Commit Resync (`B09`).
///
/// Contains only a SHA-256 scope hash, OpenMLS resync metadata, retry/cooldown counters,
/// and bounded enum strings — never raw `cid`, `userId`, `deviceId`, keys, tokens, or plaintext.
public struct MlsExternalCommitResyncTelemetryEvent: Codable, Equatable, Sendable {
    public let scopeSha256: String
    public let isResync: Bool
    public let removedOwnLeafIndex: UInt32?
    public let attemptCount: Int
    public let retryAfterSeconds: UInt64?
    public let status: MlsExternalCommitResyncStatus
    public let endpoint: String

    public init(
        scopeSha256: String,
        isResync: Bool,
        removedOwnLeafIndex: UInt32?,
        attemptCount: Int,
        retryAfterSeconds: UInt64?,
        status: MlsExternalCommitResyncStatus,
        endpoint: String
    ) {
        self.scopeSha256 = scopeSha256
        self.isResync = isResync
        self.removedOwnLeafIndex = removedOwnLeafIndex
        self.attemptCount = attemptCount
        self.retryAfterSeconds = retryAfterSeconds
        self.status = status
        self.endpoint = endpoint
    }
}

// MARK: - Typed Resync Errors

/// Raised when an External Commit Resync is deferred by either server HTTP `429`
/// (`resync_cooldown_exceeded`), batch per-item `resync_cooldown_exceeded`, or an active
/// local cooldown window honoring a prior `retry_after_seconds`.
public struct ExternalJoinResyncCooldownError: LocalizedError, Equatable, Sendable {
    public let cid: String
    public let retryAfterSeconds: UInt64
    public let attemptCount: Int
    public let isDegradedNeedsUserRetry: Bool
    public let source: String

    public init(
        cid: String,
        retryAfterSeconds: UInt64,
        attemptCount: Int,
        isDegradedNeedsUserRetry: Bool,
        source: String
    ) {
        self.cid = cid
        self.retryAfterSeconds = retryAfterSeconds
        self.attemptCount = attemptCount
        self.isDegradedNeedsUserRetry = isDegradedNeedsUserRetry
        self.source = source
    }

    public var errorDescription: String? {
        if isDegradedNeedsUserRetry {
            return "External commit resync budget exhausted (\(attemptCount) attempts); degraded_needs_user_retry (retry_after_seconds=\(retryAfterSeconds))."
        }
        return "External commit resync cooldown active (retry_after_seconds=\(retryAfterSeconds), attempts=\(attemptCount))."
    }
}

/// Raised when local per-channel External Commit Resync attempts reach `maxResyncAttempts`
/// and automatic background resync is halted until explicit user retry or reset.
public struct ExternalJoinResyncBudgetExhaustedError: LocalizedError, Equatable, Sendable {
    public let cid: String
    public let attemptCount: Int
    public let maxAttempts: Int

    public init(cid: String, attemptCount: Int, maxAttempts: Int) {
        self.cid = cid
        self.attemptCount = attemptCount
        self.maxAttempts = maxAttempts
    }

    public var errorDescription: String? {
        "External commit resync retry budget exhausted (\(attemptCount)/\(maxAttempts)); channel is degraded_needs_user_retry."
    }
}

// MARK: - Preflight & Budget State

public enum MlsExternalCommitResyncPreflight: Equatable, Sendable {
    case allowed(currentAttempts: Int)
    case cooldownActive(retryAfterSeconds: UInt64, attemptCount: Int)
    case degradedNeedsUserRetry(attemptCount: Int)
}

/// Gate result for an actual HTTP POST submission of an External Commit Resync (fresh or
/// resumed `outcome_unknown` replay).
public enum MlsExternalCommitResyncSubmissionGate: Equatable, Sendable {
    case allowed(attemptCount: Int)
    case cooldownActive(retryAfterSeconds: UInt64, attemptCount: Int)
    case degradedNeedsUserRetry(attemptCount: Int)
}

public struct MlsExternalCommitResyncRecordResult: Equatable, Sendable {
    public let attemptCount: Int
    public let isDegradedNeedsUserRetry: Bool
    public let retryAfterSeconds: UInt64?

    public init(
        attemptCount: Int,
        isDegradedNeedsUserRetry: Bool,
        retryAfterSeconds: UInt64? = nil
    ) {
        self.attemptCount = attemptCount
        self.isDegradedNeedsUserRetry = isDegradedNeedsUserRetry
        self.retryAfterSeconds = retryAfterSeconds
    }
}

public struct MlsChannelResyncBudgetState: Equatable, Sendable {
    public var attemptCount: Int = 0
    public var cooldownUntilEpochSeconds: TimeInterval? = nil
    public var lastRetryAfterSeconds: UInt64? = nil
    public var isDegradedNeedsUserRetry: Bool = false
    public var lastObservedIsResync: Bool? = nil
    public var lastRemovedOwnLeafIndex: UInt32? = nil

    public init(
        attemptCount: Int = 0,
        cooldownUntilEpochSeconds: TimeInterval? = nil,
        lastRetryAfterSeconds: UInt64? = nil,
        isDegradedNeedsUserRetry: Bool = false,
        lastObservedIsResync: Bool? = nil,
        lastRemovedOwnLeafIndex: UInt32? = nil
    ) {
        self.attemptCount = attemptCount
        self.cooldownUntilEpochSeconds = cooldownUntilEpochSeconds
        self.lastRetryAfterSeconds = lastRetryAfterSeconds
        self.isDegradedNeedsUserRetry = isDegradedNeedsUserRetry
        self.lastObservedIsResync = lastObservedIsResync
        self.lastRemovedOwnLeafIndex = lastRemovedOwnLeafIndex
    }
}

// MARK: - Per-Channel External Commit Resync Coordinator (B09)

/// Coordinates per-channel External Commit Resync cooldowns, local retry budgets
/// (`maxResyncAttempts = 3` -> `degraded_needs_user_retry`), and zero-PII structured telemetry.
///
/// Lost-response reconciliation (resuming an existing staged candidate checkpoint via B06
/// canonical receipt) is explicitly exempt from budget consumption and cooldown gating.
public final class MlsExternalCommitResyncCoordinator: @unchecked Sendable {
    /// Local per-channel maximum resync attempts before transitioning to `degraded_needs_user_retry`.
    public static let maxResyncAttempts: Int = 3
    /// Defensive fallback cooldown when a `429 resync_cooldown_exceeded` omits both JSON and header values.
    public static let defaultCooldownFallbackSeconds: UInt64 = 60
    /// Defensive upper clamp aligned with Bellboy `mls_external_commit_resync_window_secs` (`10..=86_400`).
    public static let maxCooldownSeconds: UInt64 = 86_400
    /// Canonical Bellboy reason / batch error code for resync cooldown rejection.
    public static let resyncCooldownExceededReason = "resync_cooldown_exceeded"

    private let lock = NSLock()
    private let maxAttempts: Int
    private var statesByCid: [String: MlsChannelResyncBudgetState] = [:]
    var nowEpochSeconds: () -> TimeInterval
    public var telemetryObserver: ((MlsExternalCommitResyncTelemetryEvent) -> Void)?

    public init(
        maxAttempts: Int = MlsExternalCommitResyncCoordinator.maxResyncAttempts,
        nowEpochSeconds: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
        telemetryObserver: ((MlsExternalCommitResyncTelemetryEvent) -> Void)? = nil
    ) {
        self.maxAttempts = max(1, maxAttempts)
        self.nowEpochSeconds = nowEpochSeconds
        self.telemetryObserver = telemetryObserver
    }

    public static func scopeSha256(for cid: String) -> String {
        SHA256.hash(data: Data(cid.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func clampedCooldownSeconds(_ rawSeconds: UInt64?) -> UInt64 {
        guard let rawSeconds, rawSeconds > 0 else {
            return defaultCooldownFallbackSeconds
        }
        return min(maxCooldownSeconds, max(1, rawSeconds))
    }

    /// Parses Bellboy's HTTP `429 Too Many Requests` (`reason == "resync_cooldown_exceeded"`)
    /// from an `Error`, resolving `retry_after_seconds` from the JSON body first and falling
    /// back to the HTTP `Retry-After` header.
    public static func extractCooldownRetryAfterSeconds(
        from error: Error,
        nowEpochSeconds: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> UInt64? {
        let apiError: ErmisApiError?
        if let direct = error as? ErmisApiError {
            apiError = direct
        } else if let clientError = error as? ClientError {
            apiError = clientError.underlyingError as? ErmisApiError
        } else {
            apiError = nil
        }
        guard let apiError, apiError.isResyncCooldownExceeded else {
            return nil
        }
        if let jsonSeconds = apiError.retryAfterSeconds, jsonSeconds > 0 {
            return clampedCooldownSeconds(jsonSeconds)
        }
        if let headerMs = UnifiedSyncScheduler.parseRetryAfterMs(
            apiError.retryAfterHeader,
            nowEpochSeconds: nowEpochSeconds,
            floorMs: 1_000
        ) {
            let seconds = UInt64((headerMs + 999) / 1_000)
            return clampedCooldownSeconds(seconds)
        }
        return defaultCooldownFallbackSeconds
    }

    public func state(for cid: String) -> MlsChannelResyncBudgetState {
        lock.lock()
        defer { lock.unlock() }
        return statesByCid[cid] ?? MlsChannelResyncBudgetState()
    }

    public func isDegradedNeedsUserRetry(cid: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let state = statesByCid[cid] else { return false }
        return state.isDegradedNeedsUserRetry || state.attemptCount >= maxAttempts
    }

    public func hasActiveRestriction(cid: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let state = statesByCid[cid] else { return false }
        if state.isDegradedNeedsUserRetry || state.attemptCount >= maxAttempts {
            return true
        }
        if let until = state.cooldownUntilEpochSeconds, until > nowEpochSeconds() {
            return true
        }
        return false
    }

    public func remainingCooldownSeconds(for cid: String) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard let state = statesByCid[cid] else { return nil }
        return remainingCooldownSeconds(for: state, now: nowEpochSeconds())
    }

    /// Evaluates whether a channel is permitted to start a new External Commit Resync attempt.
    ///
    /// When `isLostResponseRecovery` is `true`, always returns `.allowed` so resuming an
    /// already-staged candidate checkpoint via B06 canonical receipt is never blocked and never
    /// consumes retry budget.
    public func preflight(
        cid: String,
        endpoint: String = "single",
        isLostResponseRecovery: Bool = false
    ) -> MlsExternalCommitResyncPreflight {
        lock.lock()
        var current = statesByCid[cid] ?? MlsChannelResyncBudgetState()
        if isLostResponseRecovery {
            lock.unlock()
            return .allowed(currentAttempts: current.attemptCount)
        }
        if current.isDegradedNeedsUserRetry || current.attemptCount >= maxAttempts {
            current.isDegradedNeedsUserRetry = true
            statesByCid[cid] = current
            let event = makeEvent(
                cid: cid,
                state: current,
                isResync: current.lastObservedIsResync ?? true,
                removedOwnLeafIndex: current.lastRemovedOwnLeafIndex,
                retryAfterSeconds: remainingCooldownSeconds(for: current, now: nowEpochSeconds()),
                status: .degradedNeedsUserRetry,
                endpoint: endpoint
            )
            lock.unlock()
            emit(event)
            return .degradedNeedsUserRetry(attemptCount: current.attemptCount)
        }
        let now = nowEpochSeconds()
        if let remaining = remainingCooldownSeconds(for: current, now: now) {
            let event = makeEvent(
                cid: cid,
                state: current,
                isResync: current.lastObservedIsResync ?? true,
                removedOwnLeafIndex: current.lastRemovedOwnLeafIndex,
                retryAfterSeconds: remaining,
                status: .cooldownDeferred,
                endpoint: endpoint
            )
            let attempts = current.attemptCount
            lock.unlock()
            emit(event)
            return .cooldownActive(retryAfterSeconds: remaining, attemptCount: attempts)
        }
        let attempts = current.attemptCount
        lock.unlock()
        return .allowed(currentAttempts: attempts)
    }

    public func recordResyncStarted(
        cid: String,
        isResync: Bool,
        removedOwnLeafIndex: UInt32?,
        endpoint: String = "single"
    ) {
        lock.lock()
        var current = statesByCid[cid] ?? MlsChannelResyncBudgetState()
        current.lastObservedIsResync = isResync
        current.lastRemovedOwnLeafIndex = removedOwnLeafIndex
        statesByCid[cid] = current
        let event = makeEvent(
            cid: cid,
            state: current,
            isResync: isResync,
            removedOwnLeafIndex: removedOwnLeafIndex,
            retryAfterSeconds: nil,
            status: .started,
            endpoint: endpoint
        )
        lock.unlock()
        emit(event)
    }

    /// Gates and charges a single actual HTTP POST submission for an External Commit Resync
    /// (both fresh submissions and resumed `outcome_unknown` replays of the same `operation_id`).
    ///
    /// - Returns: `.allowed(attemptCount:)` after atomically incrementing `attemptCount` by 1,
    ///   or `.cooldownActive` / `.degradedNeedsUserRetry` without incrementing or permitting
    ///   the HTTP POST. Receipt-only lookups (`GET /external_join/operations/{id}`) MUST NOT
    ///   call this method and remain 100% free.
    public func acquireSubmissionSlot(
        cid: String,
        isResync: Bool,
        removedOwnLeafIndex: UInt32?,
        endpoint: String = "single"
    ) -> MlsExternalCommitResyncSubmissionGate {
        lock.lock()
        var current = statesByCid[cid] ?? MlsChannelResyncBudgetState()
        let now = nowEpochSeconds()
        if current.isDegradedNeedsUserRetry || current.attemptCount >= maxAttempts {
            current.isDegradedNeedsUserRetry = true
            statesByCid[cid] = current
            let event = makeEvent(
                cid: cid,
                state: current,
                isResync: isResync,
                removedOwnLeafIndex: removedOwnLeafIndex ?? current.lastRemovedOwnLeafIndex,
                retryAfterSeconds: remainingCooldownSeconds(for: current, now: now),
                status: .degradedNeedsUserRetry,
                endpoint: endpoint
            )
            let attempts = current.attemptCount
            lock.unlock()
            emit(event)
            return .degradedNeedsUserRetry(attemptCount: attempts)
        }
        if let remaining = remainingCooldownSeconds(for: current, now: now) {
            let event = makeEvent(
                cid: cid,
                state: current,
                isResync: isResync,
                removedOwnLeafIndex: removedOwnLeafIndex ?? current.lastRemovedOwnLeafIndex,
                retryAfterSeconds: remaining,
                status: .cooldownDeferred,
                endpoint: endpoint
            )
            let attempts = current.attemptCount
            lock.unlock()
            emit(event)
            return .cooldownActive(retryAfterSeconds: remaining, attemptCount: attempts)
        }
        current.attemptCount += 1
        current.lastObservedIsResync = isResync
        if let removedOwnLeafIndex {
            current.lastRemovedOwnLeafIndex = removedOwnLeafIndex
        }
        statesByCid[cid] = current
        let attempts = current.attemptCount
        lock.unlock()
        return .allowed(attemptCount: attempts)
    }

    @discardableResult
    public func recordCooldownExceeded(
        cid: String,
        isResync: Bool?,
        removedOwnLeafIndex: UInt32?,
        retryAfterSeconds: UInt64?,
        consumeAttempt: Bool = true,
        endpoint: String = "single"
    ) -> MlsExternalCommitResyncRecordResult {
        let clampedSeconds = Self.clampedCooldownSeconds(retryAfterSeconds)
        lock.lock()
        var current = statesByCid[cid] ?? MlsChannelResyncBudgetState()
        if consumeAttempt {
            current.attemptCount += 1
        }
        current.lastRetryAfterSeconds = clampedSeconds
        current.cooldownUntilEpochSeconds = nowEpochSeconds() + TimeInterval(clampedSeconds)
        if let isResync {
            current.lastObservedIsResync = isResync
        }
        if let removedOwnLeafIndex {
            current.lastRemovedOwnLeafIndex = removedOwnLeafIndex
        }
        let degraded = current.attemptCount >= maxAttempts
        if degraded {
            current.isDegradedNeedsUserRetry = true
        }
        statesByCid[cid] = current
        let status: MlsExternalCommitResyncStatus = degraded ? .degradedNeedsUserRetry : .cooldownDeferred
        let event = makeEvent(
            cid: cid,
            state: current,
            isResync: isResync ?? current.lastObservedIsResync ?? true,
            removedOwnLeafIndex: removedOwnLeafIndex ?? current.lastRemovedOwnLeafIndex,
            retryAfterSeconds: clampedSeconds,
            status: status,
            endpoint: endpoint
        )
        let result = MlsExternalCommitResyncRecordResult(
            attemptCount: current.attemptCount,
            isDegradedNeedsUserRetry: current.isDegradedNeedsUserRetry,
            retryAfterSeconds: clampedSeconds
        )
        lock.unlock()
        emit(event)
        return result
    }

    @discardableResult
    public func recordFailure(
        cid: String,
        isResync: Bool?,
        removedOwnLeafIndex: UInt32?,
        consumeAttempt: Bool = true,
        endpoint: String = "single"
    ) -> MlsExternalCommitResyncRecordResult {
        lock.lock()
        var current = statesByCid[cid] ?? MlsChannelResyncBudgetState()
        if consumeAttempt {
            current.attemptCount += 1
        }
        if let isResync {
            current.lastObservedIsResync = isResync
        }
        if let removedOwnLeafIndex {
            current.lastRemovedOwnLeafIndex = removedOwnLeafIndex
        }
        let degraded = current.attemptCount >= maxAttempts
        if degraded {
            current.isDegradedNeedsUserRetry = true
        }
        statesByCid[cid] = current
        let status: MlsExternalCommitResyncStatus = degraded ? .degradedNeedsUserRetry : .retryFailed
        let event = makeEvent(
            cid: cid,
            state: current,
            isResync: isResync ?? current.lastObservedIsResync ?? true,
            removedOwnLeafIndex: removedOwnLeafIndex ?? current.lastRemovedOwnLeafIndex,
            retryAfterSeconds: remainingCooldownSeconds(for: current, now: nowEpochSeconds()),
            status: status,
            endpoint: endpoint
        )
        let result = MlsExternalCommitResyncRecordResult(
            attemptCount: current.attemptCount,
            isDegradedNeedsUserRetry: current.isDegradedNeedsUserRetry,
            retryAfterSeconds: nil
        )
        lock.unlock()
        emit(event)
        return result
    }

    public func recordSuccess(
        cid: String,
        isResync: Bool,
        removedOwnLeafIndex: UInt32?,
        endpoint: String = "single"
    ) {
        lock.lock()
        var current = statesByCid[cid] ?? MlsChannelResyncBudgetState()
        current.attemptCount = 0
        current.cooldownUntilEpochSeconds = nil
        current.lastRetryAfterSeconds = nil
        current.isDegradedNeedsUserRetry = false
        current.lastObservedIsResync = isResync
        current.lastRemovedOwnLeafIndex = removedOwnLeafIndex
        statesByCid[cid] = current
        let event = makeEvent(
            cid: cid,
            state: current,
            isResync: isResync,
            removedOwnLeafIndex: removedOwnLeafIndex,
            retryAfterSeconds: nil,
            status: .accepted,
            endpoint: endpoint
        )
        lock.unlock()
        emit(event)
    }

    public func recordLostResponseRecovered(
        cid: String,
        isResync: Bool,
        removedOwnLeafIndex: UInt32?,
        endpoint: String = "single"
    ) {
        lock.lock()
        var current = statesByCid[cid] ?? MlsChannelResyncBudgetState()
        current.attemptCount = 0
        current.cooldownUntilEpochSeconds = nil
        current.lastRetryAfterSeconds = nil
        current.isDegradedNeedsUserRetry = false
        current.lastObservedIsResync = isResync
        current.lastRemovedOwnLeafIndex = removedOwnLeafIndex
        statesByCid[cid] = current
        let event = makeEvent(
            cid: cid,
            state: current,
            isResync: isResync,
            removedOwnLeafIndex: removedOwnLeafIndex,
            retryAfterSeconds: nil,
            status: .lostResponseRecovered,
            endpoint: endpoint
        )
        lock.unlock()
        emit(event)
    }

    /// Resets the per-channel retry budget.
    ///
    /// When `clearCooldown == false` (the cross-platform parity default for manual user retry),
    /// an active server `Retry-After` cooldown is respected: neither `cooldownUntil` nor
    /// `isDegradedNeedsUserRetry` is cleared until the cooldown expires, returning `false`.
    /// Pass `clearCooldown: true` only for explicit forced resets or session/logout reset.
    @discardableResult
    public func resetBudget(
        for cid: String,
        clearCooldown: Bool = false,
        endpoint: String = "user_retry"
    ) -> Bool {
        lock.lock()
        var current = statesByCid[cid] ?? MlsChannelResyncBudgetState()
        let now = nowEpochSeconds()
        if !clearCooldown, let remaining = remainingCooldownSeconds(for: current, now: now) {
            let event = makeEvent(
                cid: cid,
                state: current,
                isResync: current.lastObservedIsResync ?? true,
                removedOwnLeafIndex: current.lastRemovedOwnLeafIndex,
                retryAfterSeconds: remaining,
                status: .cooldownDeferred,
                endpoint: endpoint
            )
            lock.unlock()
            emit(event)
            return false
        }
        current.attemptCount = 0
        current.isDegradedNeedsUserRetry = false
        current.cooldownUntilEpochSeconds = nil
        current.lastRetryAfterSeconds = nil
        statesByCid[cid] = current
        let event = makeEvent(
            cid: cid,
            state: current,
            isResync: current.lastObservedIsResync ?? false,
            removedOwnLeafIndex: current.lastRemovedOwnLeafIndex,
            retryAfterSeconds: nil,
            status: .budgetReset,
            endpoint: endpoint
        )
        lock.unlock()
        emit(event)
        return true
    }

    public func resetAll() {
        lock.lock()
        statesByCid.removeAll()
        lock.unlock()
    }

    private func remainingCooldownSeconds(
        for state: MlsChannelResyncBudgetState,
        now: TimeInterval
    ) -> UInt64? {
        guard let until = state.cooldownUntilEpochSeconds, until > now else {
            return nil
        }
        return max(1, UInt64(ceil(until - now)))
    }

    private func makeEvent(
        cid: String,
        state: MlsChannelResyncBudgetState,
        isResync: Bool,
        removedOwnLeafIndex: UInt32?,
        retryAfterSeconds: UInt64?,
        status: MlsExternalCommitResyncStatus,
        endpoint: String
    ) -> MlsExternalCommitResyncTelemetryEvent {
        MlsExternalCommitResyncTelemetryEvent(
            scopeSha256: Self.scopeSha256(for: cid),
            isResync: isResync,
            removedOwnLeafIndex: removedOwnLeafIndex,
            attemptCount: state.attemptCount,
            retryAfterSeconds: retryAfterSeconds,
            status: status,
            endpoint: endpoint
        )
    }

    private func emit(_ event: MlsExternalCommitResyncTelemetryEvent) {
        let leafText = event.removedOwnLeafIndex.map(String.init) ?? "none"
        let retryText = event.retryAfterSeconds.map(String.init) ?? "none"
        log.info(
            "mls_external_commit_resync scope_sha256=\(event.scopeSha256) endpoint=\(event.endpoint) status=\(event.status.rawValue) is_resync=\(event.isResync) removed_own_leaf_index=\(leafText) attempt_count=\(event.attemptCount) retry_after_seconds=\(retryText)",
            subsystems: .mls
        )
        telemetryObserver?(event)
    }
}
