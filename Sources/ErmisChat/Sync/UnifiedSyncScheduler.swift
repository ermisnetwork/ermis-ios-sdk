//
// Copyright 2026 Ermis Inc.
//

import Foundation

// MARK: - Priority & Configuration

/// Five-tier priority ordering for unified client sync scheduling (`B07`, Spec §3.1).
///
/// Lower raw value means higher scheduling priority:
/// - `P0` (`p0Critical`): `send_blocked`, foreground `channel_gap`, foreground unready readiness chain.
/// - `P1` (`p1High`): `channel_open` foreground catch-up, `push_notification`, foreground `post_external_join`.
/// - `P2` (`p2Normal`): `websocket_reconnect` (debounced), background `post_external_join`, `manual_refresh`, background `channel_gap`.
/// - `P3` (`p3Low`): `cold_login` / `warm_reload` background bootstrap.
/// - `P4` (`p4Maintenance`): `periodic_poll`, maintenance/historical backfill (paused while `P0`/`P1` waiting or 429 breaker open).
public enum SyncPriority: Int, Comparable, CaseIterable, Codable, Sendable {
    case p0Critical = 0
    case p1High = 1
    case p2Normal = 2
    case p3Low = 3
    case p4Maintenance = 4

    public static func < (lhs: SyncPriority, rhs: SyncPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Returns `true` for priorities eligible to use the Reserved Foreground Slots (`P0`, `P1`).
    public var isForegroundReserved: Bool {
        self == .p0Critical || self == .p1High
    }
}

/// Configuration for `UnifiedSyncScheduler` (`B07`, Spec §3 & Cross-Platform Client Contract §2).
public struct UnifiedSyncSchedulerConfig: Equatable, Sendable {
    /// Total concurrent sync slots shared across all 3 sync lanes (`global_sync`, `channel_sync`, `e2ee_scope_sync`).
    public var maxTotalSlots: Int
    /// Slots exclusively protected for `P0`/`P1` so `P2..P4` can never starve foreground channels.
    public var reservedForegroundSlots: Int
    /// Maximum scopes merged into one pending-coalesced `e2ee_scope_sync` batch request.
    public var maxBatchScopes: Int
    /// Reconnect storm debounce window in milliseconds (spec `200–500ms`, default `300ms`).
    public var reconnectDebounceMs: Int64
    /// Base exponential backoff delay in milliseconds (`1000ms`).
    public var baseBackoffMs: Int64
    /// Maximum exponential backoff delay in milliseconds (`30_000ms`).
    public var maxBackoffMs: Int64
    /// Maximum scheduler-driven retry attempts for transient retryable errors.
    public var maxRetries: Int
    /// Anti-starvation fairness threshold `K`: consecutive `P0`/`P1` dispatches before granting 1 slot to `P2`/`P3`.
    public var fairnessHighPriorityStreakLimit: Int
    /// Anti-starvation max wait threshold in milliseconds (`10_000ms`) for the oldest eligible `P2`/`P3` job.
    public var starvationThresholdMs: Int64
    /// Minimum floor applied to HTTP `429` `Retry-After` / circuit-breaker cooldown (`1_000ms`).
    public var minRetryAfterMs: Int64
    /// Upper ratio `[0, 1]` of base backoff added as random jitter when no custom jitter provider is injected.
    public var defaultJitterRatio: Double
    /// Safety cap on sequential pagination re-submissions per logical job.
    public var maxPaginationPages: Int

    public init(
        maxTotalSlots: Int = 4,
        reservedForegroundSlots: Int = 2,
        maxBatchScopes: Int = 20,
        reconnectDebounceMs: Int64 = 300,
        baseBackoffMs: Int64 = 1_000,
        maxBackoffMs: Int64 = 30_000,
        maxRetries: Int = 3,
        fairnessHighPriorityStreakLimit: Int = 5,
        starvationThresholdMs: Int64 = 10_000,
        minRetryAfterMs: Int64 = 1_000,
        defaultJitterRatio: Double = 0.2,
        maxPaginationPages: Int = 250
    ) {
        let clampedTotal = max(2, maxTotalSlots)
        let clampedReserved = min(max(1, reservedForegroundSlots), clampedTotal - 1)
        self.maxTotalSlots = clampedTotal
        self.reservedForegroundSlots = clampedReserved
        self.maxBatchScopes = max(1, maxBatchScopes)
        self.reconnectDebounceMs = max(0, reconnectDebounceMs)
        self.baseBackoffMs = max(1, baseBackoffMs)
        self.maxBackoffMs = max(self.baseBackoffMs, maxBackoffMs)
        self.maxRetries = max(0, maxRetries)
        self.fairnessHighPriorityStreakLimit = max(1, fairnessHighPriorityStreakLimit)
        self.starvationThresholdMs = max(1, starvationThresholdMs)
        self.minRetryAfterMs = max(1, minRetryAfterMs)
        self.defaultJitterRatio = min(max(0.0, defaultJitterRatio), 1.0)
        self.maxPaginationPages = max(1, maxPaginationPages)
    }

    /// Concurrent slots available to `P2..P4` (`maxTotalSlots - reservedForegroundSlots`).
    public var maxBackgroundSlots: Int {
        max(1, maxTotalSlots - reservedForegroundSlots)
    }
}

// MARK: - Errors & Payloads

/// Typed scheduler lifecycle errors.
public enum UnifiedSyncSchedulerError: Error, Equatable, Sendable {
    case sessionCancelled(reason: String, epoch: UInt64)
    case paginationLimitExceeded(pages: Int)
}

/// Explicit retryable error wrapper useful for HTTP adapters and deterministic unit tests.
public struct UnifiedSyncRetryableError: Error, Equatable, Sendable {
    public let statusCode: Int?
    public let retryAfterHeader: String?
    public let retryAfterMs: Int64?
    public let message: String

    public init(
        statusCode: Int? = nil,
        retryAfterHeader: String? = nil,
        retryAfterMs: Int64? = nil,
        message: String = "retryable_sync_error"
    ) {
        self.statusCode = statusCode
        self.retryAfterHeader = retryAfterHeader
        self.retryAfterMs = retryAfterMs
        self.message = message
    }
}

/// Type-erased Sendable box for transporting typed HTTP payloads through `UnifiedSyncScheduler`.
public struct AnySendableBox: @unchecked Sendable {
    public let value: Any

    public init(_ value: Any) {
        self.value = value
    }

    public func typed<T>(as type: T.Type = T.self) -> T? {
        value as? T
    }
}

/// Canonical request descriptor submitted into `UnifiedSyncScheduler`.
public struct SyncJobRequest: Sendable {
    public let syncKind: SyncTelemetryKind
    public let trigger: SyncTelemetryTrigger
    public let priority: SyncPriority
    public let scopes: [String]
    public let cursorKey: String
    public let scopeCursors: [String: ScopeSyncCursorPayload]
    public let batchable: Bool
    public let isForeground: Bool
    /// Optional generation/demand token. A different non-nil tag arriving mid-flight marks
    /// the active flight `dirty = true` for one follow-up pass; an identical tag coalesces.
    public let generationTag: String?
    /// Explicitly marks an active overlapping flight `dirty = true` to run one follow-up pass.
    public let forceFollowUpIfInFlight: Bool
    /// Optional per-request retry limit override (e.g. `0` when caller owns error handling).
    public let maxRetriesOverride: Int?

    public init(
        syncKind: SyncTelemetryKind,
        trigger: SyncTelemetryTrigger,
        priority: SyncPriority? = nil,
        scopes: [String] = [],
        cursorKey: String = "",
        scopeCursors: [String: ScopeSyncCursorPayload] = [:],
        batchable: Bool? = nil,
        isForeground: Bool = false,
        generationTag: String? = nil,
        forceFollowUpIfInFlight: Bool = false,
        maxRetriesOverride: Int? = nil
    ) {
        let resolvedPriority = priority ?? UnifiedSyncScheduler.priority(for: trigger, isForeground: isForeground)
        let normalizedScopes = Self.normalizeScopes(scopes, extraKeys: scopeCursors.keys)
        self.syncKind = syncKind
        self.trigger = trigger
        self.priority = resolvedPriority
        self.scopes = normalizedScopes
        self.cursorKey = cursorKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.scopeCursors = scopeCursors
        let defaultBatchable = syncKind == .e2eeScopeSync
            && (resolvedPriority == .p2Normal || resolvedPriority == .p3Low)
            && !normalizedScopes.isEmpty
        self.batchable = batchable ?? defaultBatchable
        self.isForeground = isForeground
        self.generationTag = generationTag
        self.forceFollowUpIfInFlight = forceFollowUpIfInFlight
        self.maxRetriesOverride = maxRetriesOverride
    }

    static func normalizeScopes<S: Sequence>(
        _ scopes: [String],
        extraKeys: S
    ) -> [String] where S.Element == String {
        var set = Set<String>()
        for raw in scopes {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { set.insert(trimmed) }
        }
        for raw in extraKeys {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { set.insert(trimmed) }
        }
        return set.sorted()
    }
}

/// Execution context passed to the worker closure once `UnifiedSyncScheduler` grants a slot.
public struct SyncExecutionContext: Sendable {
    public let syncKind: SyncTelemetryKind
    public let trigger: SyncTelemetryTrigger
    public let priority: SyncPriority
    /// Sorted deduplicated scopes assigned to this execution (may contain merged pending scopes).
    public let scopes: [String]
    public let cursorKey: String
    public let scopeCursors: [String: ScopeSyncCursorPayload]
    public let sessionEpoch: UInt64
    /// 0-based retry attempt (`0` on initial attempt, `1` on first retry, etc.).
    public let attempt: Int
    /// Page index (`0` on first page, `1+` on `has_more` pagination re-submissions).
    public let pageIndex: Int
    /// Elapsed milliseconds spent waiting in the scheduler queue before slot admission.
    public let queueWaitMs: Int64
    /// Number of callers/jobs coalesced onto this flight prior to dispatch.
    public let coalescedCount: Int
    public let isFollowUp: Bool
}

/// Output returned by a worker execution closure back to `UnifiedSyncScheduler`.
public struct SyncExecutionResult: Sendable {
    public let returnedEvents: Int
    public let httpStatus: Int?
    public let hasMore: Bool
    public let nextCursorKey: String?
    public let nextScopeCursors: [String: ScopeSyncCursorPayload]?
    public let payload: AnySendableBox?

    public init(
        returnedEvents: Int = 0,
        httpStatus: Int? = 200,
        hasMore: Bool = false,
        nextCursorKey: String? = nil,
        nextScopeCursors: [String: ScopeSyncCursorPayload]? = nil,
        payload: AnySendableBox? = nil
    ) {
        self.returnedEvents = max(0, returnedEvents)
        self.httpStatus = httpStatus
        self.hasMore = hasMore
        self.nextCursorKey = nextCursorKey
        self.nextScopeCursors = nextScopeCursors
        self.payload = payload
    }
}

/// Terminal outcome resolved to all callers awaiting a scheduled sync job.
public struct SyncJobOutcome: Sendable {
    public let syncKind: SyncTelemetryKind
    public let trigger: SyncTelemetryTrigger
    public let scopesExecuted: [String]
    public let returnedEvents: Int
    public let httpStatus: Int?
    public let queueWaitMs: Int64
    public let coalescedCount: Int
    public let retryCount: Int
    public let pagesExecuted: Int
    public let wasCoalesced: Bool
    public let sessionEpoch: UInt64
    public let payload: AnySendableBox?
}

/// Privacy-safe diagnostic snapshot of `UnifiedSyncScheduler` state and counters.
public struct UnifiedSyncSchedulerSnapshot: Equatable, Sendable {
    public let sessionEpoch: UInt64
    public let activeTotalCount: Int
    public let activeBackgroundCount: Int
    public let pendingCount: Int
    public let debouncingCount: Int
    public let consecutiveHighPriorityDispatches: Int
    public let circuitOpenUntilMs: Int64
    public let totalDispatched: Int
    public let totalCoalesced: Int
    public let totalBatchMerged: Int
    public let totalRetries: Int
    public let totalDirtyFollowUps: Int
    public let totalPaginationResubmissions: Int
    public let totalFairnessGrants: Int
    public let totalCircuitBreakerTrips: Int
    public let totalSessionCancellations: Int
    public let dispatchedByKind: [SyncTelemetryKind: Int]
}

// MARK: - UnifiedSyncScheduler Actor

/// Unified cross-lane sync ingress scheduler (`B07`, Spec §2–3).
///
/// Coordinates all three client sync lanes (`global_sync`, `channel_sync`, `e2ee_scope_sync`)
/// under a shared bounded concurrency budget with reserved foreground slots, strict cursor & lane
/// isolation, deduplication, pending `e2ee_scope_sync` batch coalescing, dirty follow-up
/// re-evaluation, pagination re-submission, exponential backoff + jitter + `429` circuit breaker,
/// reconnect storm debounce, `sessionEpoch` cancellation, anti-starvation fairness, and `P0`
/// foreground channel readiness promotion.
public actor UnifiedSyncScheduler {
    public typealias Executor = @Sendable (SyncExecutionContext) async throws -> SyncExecutionResult
    public typealias ClockMsProvider = @Sendable () -> Int64
    public typealias WallClockSecondsProvider = @Sendable () -> Int64
    public typealias SleepMsProvider = @Sendable (Int64) async throws -> Void
    public typealias JitterMsProvider = @Sendable (Int64) -> Int64

    /// Maps a canonical CP05_5 sync trigger + foreground hint to its `SyncPriority` (`P0..P4`).
    public static func priority(
        for trigger: SyncTelemetryTrigger,
        isForeground: Bool = false
    ) -> SyncPriority {
        switch trigger {
        case .sendBlocked:
            return .p0Critical
        case .channelGap:
            return isForeground ? .p0Critical : .p2Normal
        case .channelOpen, .pushNotification:
            return .p1High
        case .postExternalJoin:
            return isForeground ? .p1High : .p2Normal
        case .websocketReconnect, .manualRefresh:
            return .p2Normal
        case .coldLogin, .warmReload:
            return .p3Low
        case .periodicPoll:
            return .p4Maintenance
        }
    }

    /// Parses an HTTP `Retry-After` header (non-negative seconds or RFC 7231 IMF-fixdate)
    /// into milliseconds, strictly floored to `>= floorMs` (`1000ms` by default).
    public static func parseRetryAfterMs(
        _ rawHeader: String?,
        nowEpochSeconds: Int64,
        floorMs: Int64 = 1_000
    ) -> Int64? {
        guard let rawHeader else { return nil }
        let trimmed = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let seconds = Double(trimmed), seconds.isFinite, seconds >= 0 {
            let ms = Int64((seconds * 1_000.0).rounded(.up))
            return max(floorMs, ms)
        }

        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                let targetSeconds = Int64(date.timeIntervalSince1970.rounded(.up))
                let deltaMs = max(0, targetSeconds - nowEpochSeconds) * 1_000
                return max(floorMs, deltaMs)
            }
        }
        return nil
    }

    // MARK: - Internal State Types

    private struct DedupKey: Hashable {
        let syncKind: SyncTelemetryKind
        let scopeKey: String
        let cursorKey: String
    }

    private struct Waiter {
        let continuation: CheckedContinuation<SyncJobOutcome, Error>
        let wasCoalesced: Bool
    }

    private struct DirtyFollowUp {
        var trigger: SyncTelemetryTrigger
        var priority: SyncPriority
        var scopeSet: Set<String>
        var cursorKey: String
        var scopeCursors: [String: ScopeSyncCursorPayload]
        var batchable: Bool
        var isForeground: Bool
        var generationTag: String?
        var maxRetriesOverride: Int?
        var executor: Executor
        var waiters: [Waiter]
    }

    private final class PendingJob {
        let id = UUID()
        let syncKind: SyncTelemetryKind
        var trigger: SyncTelemetryTrigger
        var priority: SyncPriority
        var scopeSet: Set<String>
        var cursorKey: String
        var scopeCursors: [String: ScopeSyncCursorPayload]
        var batchable: Bool
        var isForeground: Bool
        var generationTag: String?
        var maxRetriesOverride: Int?
        let sessionEpoch: UInt64
        let enqueuedAtMs: Int64
        var notBeforeMs: Int64
        var retryCount: Int
        var pageIndex: Int
        var accumulatedReturnedEvents: Int
        var coalescedCount: Int
        var isFollowUp: Bool
        var dirtyFollowUp: DirtyFollowUp?
        var executor: Executor
        var waiters: [Waiter]

        init(
            syncKind: SyncTelemetryKind,
            trigger: SyncTelemetryTrigger,
            priority: SyncPriority,
            scopeSet: Set<String>,
            cursorKey: String,
            scopeCursors: [String: ScopeSyncCursorPayload],
            batchable: Bool,
            isForeground: Bool,
            generationTag: String?,
            maxRetriesOverride: Int?,
            sessionEpoch: UInt64,
            enqueuedAtMs: Int64,
            notBeforeMs: Int64,
            retryCount: Int = 0,
            pageIndex: Int = 0,
            accumulatedReturnedEvents: Int = 0,
            coalescedCount: Int = 0,
            isFollowUp: Bool = false,
            dirtyFollowUp: DirtyFollowUp? = nil,
            executor: @escaping Executor,
            waiters: [Waiter]
        ) {
            self.syncKind = syncKind
            self.trigger = trigger
            self.priority = priority
            self.scopeSet = scopeSet
            self.cursorKey = cursorKey
            self.scopeCursors = scopeCursors
            self.batchable = batchable
            self.isForeground = isForeground
            self.generationTag = generationTag
            self.maxRetriesOverride = maxRetriesOverride
            self.sessionEpoch = sessionEpoch
            self.enqueuedAtMs = enqueuedAtMs
            self.notBeforeMs = notBeforeMs
            self.retryCount = retryCount
            self.pageIndex = pageIndex
            self.accumulatedReturnedEvents = accumulatedReturnedEvents
            self.coalescedCount = coalescedCount
            self.isFollowUp = isFollowUp
            self.dirtyFollowUp = dirtyFollowUp
            self.executor = executor
            self.waiters = waiters
        }

        var normalizedScopes: [String] {
            scopeSet.sorted()
        }

        var dedupKey: DedupKey {
            DedupKey(
                syncKind: syncKind,
                scopeKey: scopeSet.isEmpty ? "*" : normalizedScopes.joined(separator: "|"),
                cursorKey: cursorKey
            )
        }
    }

    private final class ActiveFlight {
        let id: UUID
        let job: PendingJob
        let occupiesBackgroundSlot: Bool
        let queueWaitMs: Int64
        var task: Task<Void, Never>?

        init(id: UUID, job: PendingJob, occupiesBackgroundSlot: Bool, queueWaitMs: Int64) {
            self.id = id
            self.job = job
            self.occupiesBackgroundSlot = occupiesBackgroundSlot
            self.queueWaitMs = queueWaitMs
        }
    }

    private final class PendingDebounce {
        let syncKind: SyncTelemetryKind
        var generation: UInt64
        let sessionEpoch: UInt64
        var scopeSet: Set<String>
        var cursorKey: String
        var scopeCursors: [String: ScopeSyncCursorPayload]
        var executor: Executor
        var waiters: [Waiter]
        var timerTask: Task<Void, Never>?

        init(
            syncKind: SyncTelemetryKind,
            generation: UInt64,
            sessionEpoch: UInt64,
            scopeSet: Set<String>,
            cursorKey: String,
            scopeCursors: [String: ScopeSyncCursorPayload],
            executor: @escaping Executor,
            waiters: [Waiter]
        ) {
            self.syncKind = syncKind
            self.generation = generation
            self.sessionEpoch = sessionEpoch
            self.scopeSet = scopeSet
            self.cursorKey = cursorKey
            self.scopeCursors = scopeCursors
            self.executor = executor
            self.waiters = waiters
        }
    }

    private struct RetryClassification {
        let isRetryable: Bool
        let isRateLimited: Bool
        let statusCode: Int?
        let retryAfterMs: Int64?
    }

    // MARK: - Stored Properties

    public let config: UnifiedSyncSchedulerConfig
    private let clockMs: ClockMsProvider
    private let wallClockSeconds: WallClockSecondsProvider
    private let sleepMs: SleepMsProvider
    private let jitterMs: JitterMsProvider

    private var sessionEpoch: UInt64 = 1
    private var activeFlights: [UUID: ActiveFlight] = [:]
    private var activeTotalCount: Int = 0
    private var activeBackgroundCount: Int = 0
    private var pendingQueue: [PendingJob] = []
    private var pendingDebounces: [SyncTelemetryKind: PendingDebounce] = [:]
    private var wakeupTimerTasks: [UUID: Task<Void, Never>] = [:]
    private var consecutiveHighPriorityDispatches: Int = 0
    private var circuitOpenUntilMs: Int64 = 0

    // Observability counters (zero PII).
    private var totalDispatched: Int = 0
    private var totalCoalesced: Int = 0
    private var totalBatchMerged: Int = 0
    private var totalRetries: Int = 0
    private var totalDirtyFollowUps: Int = 0
    private var totalPaginationResubmissions: Int = 0
    private var totalFairnessGrants: Int = 0
    private var totalCircuitBreakerTrips: Int = 0
    private var totalSessionCancellations: Int = 0
    private var dispatchedByKind: [SyncTelemetryKind: Int] = [:]

    public init(
        config: UnifiedSyncSchedulerConfig = UnifiedSyncSchedulerConfig(),
        clockMs: @escaping ClockMsProvider = { Int64(ProcessInfo.processInfo.systemUptime * 1_000.0) },
        wallClockSeconds: @escaping WallClockSecondsProvider = { Int64(Date().timeIntervalSince1970) },
        sleepMs: @escaping SleepMsProvider = { ms in
            let clamped = max(0, ms)
            guard clamped > 0 else { return }
            try await Task.sleep(nanoseconds: UInt64(clamped) * 1_000_000)
        },
        jitterMs: JitterMsProvider? = nil
    ) {
        self.config = config
        self.clockMs = clockMs
        self.wallClockSeconds = wallClockSeconds
        self.sleepMs = sleepMs
        let ratio = config.defaultJitterRatio
        self.jitterMs = jitterMs ?? { base in
            guard ratio > 0, base > 0 else { return 0 }
            let upper = max(1, Int64(Double(base) * ratio))
            return Int64.random(in: 0...upper)
        }
    }

    // MARK: - Public Scheduling API

    /// Current monotonic session epoch.
    public var currentSessionEpoch: UInt64 {
        sessionEpoch
    }

    /// Returns a privacy-safe metrics and queue state snapshot.
    public func snapshot() -> UnifiedSyncSchedulerSnapshot {
        UnifiedSyncSchedulerSnapshot(
            sessionEpoch: sessionEpoch,
            activeTotalCount: activeTotalCount,
            activeBackgroundCount: activeBackgroundCount,
            pendingCount: pendingQueue.count,
            debouncingCount: pendingDebounces.count,
            consecutiveHighPriorityDispatches: consecutiveHighPriorityDispatches,
            circuitOpenUntilMs: circuitOpenUntilMs,
            totalDispatched: totalDispatched,
            totalCoalesced: totalCoalesced,
            totalBatchMerged: totalBatchMerged,
            totalRetries: totalRetries,
            totalDirtyFollowUps: totalDirtyFollowUps,
            totalPaginationResubmissions: totalPaginationResubmissions,
            totalFairnessGrants: totalFairnessGrants,
            totalCircuitBreakerTrips: totalCircuitBreakerTrips,
            totalSessionCancellations: totalSessionCancellations,
            dispatchedByKind: dispatchedByKind
        )
    }

    /// Schedules a sync job through the unified priority, dedup, coalesce, retry, and fairness engine.
    public func schedule(
        _ request: SyncJobRequest,
        execute: @escaping Executor
    ) async throws -> SyncJobOutcome {
        try await withCheckedThrowingContinuation { continuation in
            enqueueRequest(request, execute: execute, continuation: continuation)
        }
    }

    /// Schedules a `websocket_reconnect` sync with storm debouncing (`config.reconnectDebounceMs`,
    /// default `300ms`). Rapid disconnect/reconnect flaps within the debounce window collapse into
    /// a single `P2` reconnect sync wave shared by all awaiting callers.
    public func scheduleReconnectSync(
        syncKind: SyncTelemetryKind = .globalSync,
        scopes: [String] = [],
        cursorKey: String = "",
        scopeCursors: [String: ScopeSyncCursorPayload] = [:],
        execute: @escaping Executor
    ) async throws -> SyncJobOutcome {
        let normalizedScopes = SyncJobRequest.normalizeScopes(scopes, extraKeys: scopeCursors.keys)
        let normalizedCursor = cursorKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard config.reconnectDebounceMs > 0 else {
            let req = SyncJobRequest(
                syncKind: syncKind,
                trigger: .websocketReconnect,
                priority: .p2Normal,
                scopes: normalizedScopes,
                cursorKey: normalizedCursor,
                scopeCursors: scopeCursors,
                isForeground: false
            )
            return try await schedule(req, execute: execute)
        }

        return try await withCheckedThrowingContinuation { continuation in
            let currentEpoch = sessionEpoch
            if let existing = pendingDebounces[syncKind], existing.sessionEpoch == currentEpoch {
                existing.timerTask?.cancel()
                existing.generation &+= 1
                existing.scopeSet.formUnion(normalizedScopes)
                if !normalizedCursor.isEmpty {
                    existing.cursorKey = normalizedCursor
                }
                for (cid, cursor) in scopeCursors {
                    existing.scopeCursors[cid] = cursor
                }
                existing.executor = execute
                existing.waiters.append(Waiter(continuation: continuation, wasCoalesced: true))
                totalCoalesced += 1
                armDebounceTimer(for: syncKind, debounce: existing)
            } else {
                let debounce = PendingDebounce(
                    syncKind: syncKind,
                    generation: 1,
                    sessionEpoch: currentEpoch,
                    scopeSet: Set(normalizedScopes),
                    cursorKey: normalizedCursor,
                    scopeCursors: scopeCursors,
                    executor: execute,
                    waiters: [Waiter(continuation: continuation, wasCoalesced: false)]
                )
                pendingDebounces[syncKind] = debounce
                armDebounceTimer(for: syncKind, debounce: debounce)
            }
        }
    }

    /// Rule 8: Promotes an unready foreground channel's `GroupInfo -> ExternalJoin -> ScopeSync`
    /// readiness chain to `P0` on a Reserved Foreground Slot and promotes any pending sync jobs
    /// targeting `cid`.
    public func promoteChannelReadiness(
        cid: String,
        trigger: SyncTelemetryTrigger = .sendBlocked,
        syncKind: SyncTelemetryKind = .e2eeScopeSync,
        cursorKey: String = "",
        execute: @escaping Executor
    ) async throws -> SyncJobOutcome {
        promotePendingScope(cid: cid, to: .p0Critical)
        let request = SyncJobRequest(
            syncKind: syncKind,
            trigger: trigger,
            priority: .p0Critical,
            scopes: [cid],
            cursorKey: cursorKey,
            batchable: false,
            isForeground: true
        )
        return try await schedule(request, execute: execute)
    }

    /// Promotes any pending queued jobs targeting `cid` (or global sync) to at least `priority`
    /// and immediately triggers dispatch evaluation.
    public func promotePendingScope(cid: String, to priority: SyncPriority = .p0Critical) {
        let trimmed = cid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var promoted = false
        for job in pendingQueue {
            if job.scopeSet.contains(trimmed) && priority < job.priority {
                job.priority = priority
                if priority.isForegroundReserved {
                    job.isForeground = true
                    job.batchable = false
                }
                promoted = true
            }
        }
        if promoted {
            dispatchIfPossible()
        }
    }

    /// Rule 6: Atomically advances `sessionEpoch`, cancels all pending queued jobs, debounce
    /// timers, retry timers, and in-flight tasks with `UnifiedSyncSchedulerError.sessionCancelled`,
    /// guaranteeing zero cross-account writes from late stale-epoch completions.
    @discardableResult
    public func advanceSessionEpoch(reason: String) -> UInt64 {
        let cancelledEpoch = sessionEpoch
        sessionEpoch &+= 1
        let cancelError = UnifiedSyncSchedulerError.sessionCancelled(reason: reason, epoch: cancelledEpoch)

        var cancelledWaiters: [Waiter] = []

        // 1. Cancel all debounced reconnect jobs.
        let debounces = Array(pendingDebounces.values)
        pendingDebounces.removeAll()
        for debounce in debounces {
            debounce.timerTask?.cancel()
            debounce.timerTask = nil
            cancelledWaiters.append(contentsOf: debounce.waiters)
            debounce.waiters.removeAll()
        }

        // 2. Cancel all scheduled retry/circuit wakeup timers.
        let timers = Array(wakeupTimerTasks.values)
        wakeupTimerTasks.removeAll()
        for task in timers {
            task.cancel()
        }

        // 3. Cancel all pending queued jobs.
        let queued = pendingQueue
        pendingQueue.removeAll()
        for job in queued {
            cancelledWaiters.append(contentsOf: job.waiters)
            job.waiters.removeAll()
            if let dirty = job.dirtyFollowUp {
                cancelledWaiters.append(contentsOf: dirty.waiters)
            }
            job.dirtyFollowUp = nil
        }

        // 4. Cancel and detach all active in-flight tasks.
        let running = Array(activeFlights.values)
        activeFlights.removeAll()
        activeTotalCount = 0
        activeBackgroundCount = 0
        for flight in running {
            flight.task?.cancel()
            flight.task = nil
            cancelledWaiters.append(contentsOf: flight.job.waiters)
            flight.job.waiters.removeAll()
            if let dirty = flight.job.dirtyFollowUp {
                cancelledWaiters.append(contentsOf: dirty.waiters)
            }
            flight.job.dirtyFollowUp = nil
        }

        // 5. Reset fairness & circuit breaker state for the new session.
        consecutiveHighPriorityDispatches = 0
        circuitOpenUntilMs = 0
        totalSessionCancellations += cancelledWaiters.count

        for waiter in cancelledWaiters {
            waiter.continuation.resume(throwing: cancelError)
        }
        return sessionEpoch
    }

    /// Manually re-evaluates eligible timers/queued jobs (helpful when advancing an injectable clock in tests).
    public func pollTimers() {
        dispatchIfPossible()
    }

    /// Returns `true` if the `429` circuit breaker is currently open at `clockMs()`.
    public func isCircuitBreakerOpen() -> Bool {
        clockMs() < circuitOpenUntilMs
    }

    // MARK: - Enqueue, Deduplication, Coalescing & Dirty Marking

    private func enqueueRequest(
        _ request: SyncJobRequest,
        execute: @escaping Executor,
        continuation: CheckedContinuation<SyncJobOutcome, Error>
    ) {
        let nowMs = clockMs()
        let scopeSet = Set(request.scopes)
        let dedupKey = DedupKey(
            syncKind: request.syncKind,
            scopeKey: scopeSet.isEmpty ? "*" : request.scopes.joined(separator: "|"),
            cursorKey: request.cursorKey
        )

        // 1. Check active in-flight executions of the SAME syncKind (strict lane/cursor isolation).
        if let active = findMatchingActiveFlight(
            syncKind: request.syncKind,
            dedupKey: dedupKey,
            scopeSet: scopeSet,
            cursorKey: request.cursorKey,
            scopeCursors: request.scopeCursors
        ) {
            let job = active.job
            let requiresFollowUp = shouldMarkDirtyFollowUp(existing: job, incoming: request, incomingScopes: scopeSet)
            if requiresFollowUp {
                // Rule 3: Mark active flight dirty and coalesce into 1 follow-up pass after completion.
                mergeIntoDirtyFollowUp(
                    existing: job,
                    request: request,
                    scopeSet: scopeSet,
                    execute: execute,
                    continuation: continuation
                )
            } else {
                // Rule 1: Exact-key or active-superset coverage -> await exact same in-flight task.
                job.coalescedCount += 1
                totalCoalesced += 1
                job.waiters.append(Waiter(continuation: continuation, wasCoalesced: true))
            }
            return
        }

        // 2. Check pending queued jobs of the SAME syncKind for dedup + priority promotion.
        if let pending = findMatchingPendingJob(
            syncKind: request.syncKind,
            dedupKey: dedupKey,
            scopeSet: scopeSet,
            cursorKey: request.cursorKey,
            scopeCursors: request.scopeCursors
        ) {
            pending.coalescedCount += 1
            totalCoalesced += 1
            if request.priority < pending.priority {
                pending.priority = request.priority
                pending.trigger = request.trigger
                if request.priority.isForegroundReserved {
                    pending.isForeground = true
                    pending.batchable = false
                }
            }
            if let tag = request.generationTag {
                pending.generationTag = tag
            }
            pending.waiters.append(Waiter(continuation: continuation, wasCoalesced: true))
            dispatchIfPossible()
            return
        }

        // 3. Enqueue a new pending job.
        let job = PendingJob(
            syncKind: request.syncKind,
            trigger: request.trigger,
            priority: request.priority,
            scopeSet: scopeSet,
            cursorKey: request.cursorKey,
            scopeCursors: request.scopeCursors,
            batchable: request.batchable,
            isForeground: request.isForeground,
            generationTag: request.generationTag,
            maxRetriesOverride: request.maxRetriesOverride,
            sessionEpoch: sessionEpoch,
            enqueuedAtMs: nowMs,
            notBeforeMs: nowMs,
            executor: execute,
            waiters: [Waiter(continuation: continuation, wasCoalesced: false)]
        )
        pendingQueue.append(job)
        dispatchIfPossible()
    }

    private func findMatchingActiveFlight(
        syncKind: SyncTelemetryKind,
        dedupKey: DedupKey,
        scopeSet: Set<String>,
        cursorKey: String,
        scopeCursors: [String: ScopeSyncCursorPayload]
    ) -> ActiveFlight? {
        // Prefer exact key match first.
        for flight in activeFlights.values where flight.job.syncKind == syncKind && flight.job.sessionEpoch == sessionEpoch {
            if flight.job.dedupKey == dedupKey {
                return flight
            }
        }
        // Check active-superset coverage or overlapping scope (for Rule 1 superset or Rule 3 dirty follow-up).
        for flight in activeFlights.values where flight.job.syncKind == syncKind && flight.job.sessionEpoch == sessionEpoch {
            if coversOrOverlaps(
                existing: flight.job,
                incomingScopes: scopeSet,
                incomingCursorKey: cursorKey,
                incomingScopeCursors: scopeCursors,
                allowOverlapForDirty: true
            ) {
                return flight
            }
        }
        return nil
    }

    private func findMatchingPendingJob(
        syncKind: SyncTelemetryKind,
        dedupKey: DedupKey,
        scopeSet: Set<String>,
        cursorKey: String,
        scopeCursors: [String: ScopeSyncCursorPayload]
    ) -> PendingJob? {
        for job in pendingQueue where job.syncKind == syncKind && job.sessionEpoch == sessionEpoch {
            if job.dedupKey == dedupKey {
                return job
            }
        }
        for job in pendingQueue where job.syncKind == syncKind && job.sessionEpoch == sessionEpoch {
            if coversOrOverlaps(
                existing: job,
                incomingScopes: scopeSet,
                incomingCursorKey: cursorKey,
                incomingScopeCursors: scopeCursors,
                allowOverlapForDirty: false
            ) {
                return job
            }
        }
        return nil
    }

    private func coversOrOverlaps(
        existing: PendingJob,
        incomingScopes: Set<String>,
        incomingCursorKey: String,
        incomingScopeCursors: [String: ScopeSyncCursorPayload],
        allowOverlapForDirty: Bool
    ) -> Bool {
        let scopesCovered: Bool
        switch existing.syncKind {
        case .globalSync:
            // Unscoped full global sync covers any global sync subset; scoped global sync covers subsets.
            if existing.scopeSet.isEmpty {
                scopesCovered = true
            } else if incomingScopes.isEmpty {
                scopesCovered = false
            } else {
                scopesCovered = incomingScopes.isSubset(of: existing.scopeSet)
            }
        case .e2eeScopeSync:
            if existing.scopeSet.isEmpty && incomingScopes.isEmpty {
                scopesCovered = true
            } else if !incomingScopes.isEmpty {
                scopesCovered = incomingScopes.isSubset(of: existing.scopeSet)
            } else {
                scopesCovered = false
            }
        case .channelSync:
            scopesCovered = !incomingScopes.isEmpty && existing.scopeSet == incomingScopes
        }

        if scopesCovered {
            if allowOverlapForDirty {
                return true
            }
            return cursorsCompatible(
                existing: existing,
                incomingCursorKey: incomingCursorKey,
                incomingScopeCursors: incomingScopeCursors
            )
        }
        return false
    }

    private func cursorsCompatible(
        existing: PendingJob,
        incomingCursorKey: String,
        incomingScopeCursors: [String: ScopeSyncCursorPayload]
    ) -> Bool {
        if !incomingScopeCursors.isEmpty {
            for (scope, cursor) in incomingScopeCursors {
                if let existingCursor = existing.scopeCursors[scope], existingCursor != cursor {
                    return false
                }
            }
        }
        if incomingCursorKey.isEmpty || existing.cursorKey.isEmpty {
            return true
        }
        return incomingCursorKey == existing.cursorKey
    }

    private func shouldMarkDirtyFollowUp(
        existing: PendingJob,
        incoming: SyncJobRequest,
        incomingScopes: Set<String>
    ) -> Bool {
        if incoming.forceFollowUpIfInFlight {
            return true
        }
        if let incomingTag = incoming.generationTag, incomingTag != existing.generationTag {
            return true
        }
        if !cursorsCompatible(
            existing: existing,
            incomingCursorKey: incoming.cursorKey,
            incomingScopeCursors: incoming.scopeCursors
        ) {
            return true
        }
        // Check if incoming has scopes not covered by existing (when global empty wasn't covering).
        if !existing.scopeSet.isEmpty && !incomingScopes.isEmpty && !incomingScopes.isSubset(of: existing.scopeSet) {
            return true
        }
        return false
    }

    private func mergeIntoDirtyFollowUp(
        existing: PendingJob,
        request: SyncJobRequest,
        scopeSet: Set<String>,
        execute: @escaping Executor,
        continuation: CheckedContinuation<SyncJobOutcome, Error>
    ) {
        if var dirty = existing.dirtyFollowUp {
            if request.priority < dirty.priority {
                dirty.priority = request.priority
                dirty.trigger = request.trigger
            }
            dirty.scopeSet.formUnion(scopeSet)
            if !request.cursorKey.isEmpty {
                dirty.cursorKey = request.cursorKey
            }
            for (cid, cursor) in request.scopeCursors {
                dirty.scopeCursors[cid] = cursor
            }
            dirty.isForeground = dirty.isForeground || request.isForeground
            dirty.batchable = dirty.batchable && request.batchable
            if let tag = request.generationTag {
                dirty.generationTag = tag
            }
            dirty.executor = execute
            dirty.waiters.append(Waiter(continuation: continuation, wasCoalesced: true))
            existing.dirtyFollowUp = dirty
            totalCoalesced += 1
        } else {
            existing.dirtyFollowUp = DirtyFollowUp(
                trigger: request.trigger,
                priority: request.priority,
                scopeSet: scopeSet,
                cursorKey: request.cursorKey,
                scopeCursors: request.scopeCursors,
                batchable: request.batchable,
                isForeground: request.isForeground,
                generationTag: request.generationTag,
                maxRetriesOverride: request.maxRetriesOverride,
                executor: execute,
                waiters: [Waiter(continuation: continuation, wasCoalesced: false)]
            )
            totalDirtyFollowUps += 1
        }
    }

    // MARK: - Reconnect Debounce

    private func armDebounceTimer(for syncKind: SyncTelemetryKind, debounce: PendingDebounce) {
        let targetGeneration = debounce.generation
        let targetEpoch = debounce.sessionEpoch
        let delayMs = config.reconnectDebounceMs
        let sleepProvider = self.sleepMs

        debounce.timerTask = Task { [weak self] in
            do {
                try await sleepProvider(delayMs)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.fireDebounce(syncKind: syncKind, generation: targetGeneration, epoch: targetEpoch)
        }
    }

    private func fireDebounce(syncKind: SyncTelemetryKind, generation: UInt64, epoch: UInt64) {
        guard epoch == sessionEpoch,
              let debounce = pendingDebounces[syncKind],
              debounce.generation == generation,
              debounce.sessionEpoch == epoch else {
            return
        }
        pendingDebounces.removeValue(forKey: syncKind)
        debounce.timerTask = nil

        let waiters = debounce.waiters
        debounce.waiters.removeAll()
        guard !waiters.isEmpty else { return }

        let nowMs = clockMs()
        let coalescedFromStorm = max(0, waiters.count - 1)
        let scopeSet = debounce.scopeSet
        let dedupKey = DedupKey(
            syncKind: syncKind,
            scopeKey: scopeSet.isEmpty ? "*" : scopeSet.sorted().joined(separator: "|"),
            cursorKey: debounce.cursorKey
        )

        // If an identical active flight is already running when debounce settles, coalesce onto it!
        if let active = findMatchingActiveFlight(
            syncKind: syncKind,
            dedupKey: dedupKey,
            scopeSet: scopeSet,
            cursorKey: debounce.cursorKey,
            scopeCursors: debounce.scopeCursors
        ), cursorsCompatible(existing: active.job, incomingCursorKey: debounce.cursorKey, incomingScopeCursors: debounce.scopeCursors) {
            active.job.coalescedCount += waiters.count
            totalCoalesced += 1
            for w in waiters {
                active.job.waiters.append(Waiter(continuation: w.continuation, wasCoalesced: true))
            }
            return
        }

        // If an identical pending job is already queued, coalesce onto it!
        if let pending = findMatchingPendingJob(
            syncKind: syncKind,
            dedupKey: dedupKey,
            scopeSet: scopeSet,
            cursorKey: debounce.cursorKey,
            scopeCursors: debounce.scopeCursors
        ) {
            pending.coalescedCount += waiters.count
            totalCoalesced += 1
            if SyncPriority.p2Normal < pending.priority {
                pending.priority = .p2Normal
            }
            for w in waiters {
                pending.waiters.append(Waiter(continuation: w.continuation, wasCoalesced: true))
            }
            dispatchIfPossible()
            return
        }

        let job = PendingJob(
            syncKind: syncKind,
            trigger: .websocketReconnect,
            priority: .p2Normal,
            scopeSet: scopeSet,
            cursorKey: debounce.cursorKey,
            scopeCursors: debounce.scopeCursors,
            batchable: syncKind == .e2eeScopeSync && !scopeSet.isEmpty,
            isForeground: false,
            generationTag: nil,
            maxRetriesOverride: nil,
            sessionEpoch: epoch,
            enqueuedAtMs: nowMs,
            notBeforeMs: nowMs,
            coalescedCount: coalescedFromStorm,
            executor: debounce.executor,
            waiters: waiters
        )
        pendingQueue.append(job)
        dispatchIfPossible()
    }

    // MARK: - Dispatch, Reserved Foreground Slots, Batch Coalescing & Fairness

    private func dispatchIfPossible() {
        while activeTotalCount < config.maxTotalSlots && !pendingQueue.isEmpty {
            let nowMs = clockMs()
            guard let selectedIndex = selectNextEligibleJobIndex(nowMs: nowMs) else {
                break
            }
            let job = pendingQueue.remove(at: selectedIndex)

            // Rule 2: Pending coalescing for batchable `e2ee_scope_sync` jobs in the same priority tier (`P2`/`P3`).
            if job.syncKind == .e2eeScopeSync
                && job.batchable
                && (job.priority == .p2Normal || job.priority == .p3Low)
                && job.scopeSet.count < config.maxBatchScopes {
                coalescePendingE2eeScopeBatch(into: job, nowMs: nowMs)
            }

            launchFlight(job, nowMs: nowMs)
        }
    }

    private func selectNextEligibleJobIndex(nowMs: Int64) -> Int? {
        let circuitOpen = nowMs < circuitOpenUntilMs
        let hasPendingHighPriority = pendingQueue.contains { $0.priority.isForegroundReserved }

        var eligibleIndices: [Int] = []
        eligibleIndices.reserveCapacity(pendingQueue.count)
        for index in pendingQueue.indices {
            let job = pendingQueue[index]
            guard job.sessionEpoch == sessionEpoch else { continue }
            guard job.notBeforeMs <= nowMs else { continue }

            if job.priority == .p4Maintenance {
                // Spec §3.1: Pause P4 while any P0/P1 is waiting or 429 circuit breaker is open.
                guard !circuitOpen && !hasPendingHighPriority else { continue }
            }

            if job.priority.isForegroundReserved {
                // P0/P1 may acquire either a Reserved Foreground Slot or any open general slot.
                guard activeTotalCount < config.maxTotalSlots else { continue }
            } else {
                // P2..P4 are strictly capped at `maxBackgroundSlots` so Reserved Foreground Slots remain protected.
                guard activeTotalCount < config.maxTotalSlots
                        && activeBackgroundCount < config.maxBackgroundSlots else { continue }
                if circuitOpen && job.retryCount > 0 {
                    continue
                }
            }
            eligibleIndices.append(index)
        }

        guard !eligibleIndices.isEmpty else { return nil }

        // Rule 7: Anti-Starvation Fairness (`K` consecutive P0/P1 dispatches OR `>= starvationThresholdMs` wait).
        let eligibleP2P3 = eligibleIndices.filter {
            let p = pendingQueue[$0].priority
            return p == .p2Normal || p == .p3Low
        }
        if let oldestFairnessIdx = eligibleP2P3.min(by: {
            pendingQueue[$0].enqueuedAtMs < pendingQueue[$1].enqueuedAtMs
        }) {
            let oldestWaitMs = nowMs - pendingQueue[oldestFairnessIdx].enqueuedAtMs
            let streakReached = consecutiveHighPriorityDispatches >= config.fairnessHighPriorityStreakLimit
            let starvedByTime = oldestWaitMs >= config.starvationThresholdMs
            let hasHigherPriorityCompeting = eligibleIndices.contains { pendingQueue[$0].priority.isForegroundReserved }
            if (streakReached || starvedByTime) && hasHigherPriorityCompeting {
                consecutiveHighPriorityDispatches = 0
                totalFairnessGrants += 1
                return oldestFairnessIdx
            }
        }

        // Standard strict priority selection (FIFO within equal priority).
        let chosenIndex = eligibleIndices.min { lhs, rhs in
            let a = pendingQueue[lhs]
            let b = pendingQueue[rhs]
            if a.priority != b.priority {
                return a.priority < b.priority
            }
            return a.enqueuedAtMs < b.enqueuedAtMs
        }

        if let chosenIndex {
            if pendingQueue[chosenIndex].priority.isForegroundReserved {
                consecutiveHighPriorityDispatches += 1
            } else {
                consecutiveHighPriorityDispatches = 0
            }
        }
        return chosenIndex
    }

    private func coalescePendingE2eeScopeBatch(into primary: PendingJob, nowMs: Int64) {
        var idx = 0
        while idx < pendingQueue.count && primary.scopeSet.count < config.maxBatchScopes {
            let candidate = pendingQueue[idx]
            let sameTier = candidate.syncKind == .e2eeScopeSync
                && candidate.batchable
                && candidate.priority == primary.priority
                && candidate.sessionEpoch == primary.sessionEpoch
                && candidate.notBeforeMs <= nowMs
                && !candidate.scopeSet.isEmpty
            guard sameTier else {
                idx += 1
                continue
            }

            let mergedScopes = primary.scopeSet.union(candidate.scopeSet)
            guard mergedScopes.count <= config.maxBatchScopes else {
                idx += 1
                continue
            }

            // Avoid clobbering conflicting cursors for the same scope if both specify explicit cursors.
            var cursorConflict = false
            for (scope, cursor) in candidate.scopeCursors {
                if let existingCursor = primary.scopeCursors[scope], existingCursor != cursor {
                    cursorConflict = true
                    break
                }
            }
            if cursorConflict {
                idx += 1
                continue
            }

            pendingQueue.remove(at: idx)
            primary.scopeSet = mergedScopes
            for (scope, cursor) in candidate.scopeCursors {
                primary.scopeCursors[scope] = cursor
            }
            if primary.cursorKey.isEmpty {
                primary.cursorKey = candidate.cursorKey
            } else if !candidate.cursorKey.isEmpty && candidate.cursorKey != primary.cursorKey {
                primary.cursorKey = "batch:\(mergedScopes.count)"
            }
            primary.coalescedCount += 1 + candidate.coalescedCount
            totalBatchMerged += 1
            totalCoalesced += 1
            for waiter in candidate.waiters {
                primary.waiters.append(Waiter(continuation: waiter.continuation, wasCoalesced: true))
            }
            candidate.waiters.removeAll()
        }
    }

    private func launchFlight(_ job: PendingJob, nowMs: Int64) {
        let occupiesBackground = !job.priority.isForegroundReserved
        let queueWaitMs = max(0, nowMs - job.enqueuedAtMs)
        let flightId = UUID()
        let flight = ActiveFlight(
            id: flightId,
            job: job,
            occupiesBackgroundSlot: occupiesBackground,
            queueWaitMs: queueWaitMs
        )
        activeFlights[flightId] = flight
        activeTotalCount += 1
        if occupiesBackground {
            activeBackgroundCount += 1
        }
        totalDispatched += 1
        dispatchedByKind[job.syncKind, default: 0] += 1

        let context = SyncExecutionContext(
            syncKind: job.syncKind,
            trigger: job.trigger,
            priority: job.priority,
            scopes: job.normalizedScopes,
            cursorKey: job.cursorKey,
            scopeCursors: job.scopeCursors,
            sessionEpoch: job.sessionEpoch,
            attempt: job.retryCount,
            pageIndex: job.pageIndex,
            queueWaitMs: queueWaitMs,
            coalescedCount: job.coalescedCount,
            isFollowUp: job.isFollowUp
        )
        let executor = job.executor
        let epoch = job.sessionEpoch

        flight.task = Task { [weak self] in
            let result: Result<SyncExecutionResult, Error>
            do {
                let output = try await executor(context)
                result = .success(output)
            } catch {
                result = .failure(error)
            }
            await self?.handleFlightCompletion(flightId: flightId, epoch: epoch, result: result)
        }
    }

    private func handleFlightCompletion(
        flightId: UUID,
        epoch: UInt64,
        result: Result<SyncExecutionResult, Error>
    ) {
        // Rule 6: Discard late completions from stale session epochs immediately (0 cross-account writes).
        guard epoch == sessionEpoch, let flight = activeFlights.removeValue(forKey: flightId) else {
            return
        }
        activeTotalCount = max(0, activeTotalCount - 1)
        if flight.occupiesBackgroundSlot {
            activeBackgroundCount = max(0, activeBackgroundCount - 1)
        }

        let job = flight.job
        let nowMs = clockMs()

        switch result {
        case .success(let output):
            let totalEvents = job.accumulatedReturnedEvents + output.returnedEvents
            let pagesExecuted = job.pageIndex + 1

            // Rule 4: Pagination re-submission back through UnifiedSyncScheduler.
            if output.hasMore {
                guard pagesExecuted < config.maxPaginationPages else {
                    let error = UnifiedSyncSchedulerError.paginationLimitExceeded(pages: pagesExecuted)
                    failWaiters(job.waiters, error: error)
                    enqueueDirtyFollowUpIfNeeded(job: job, nowMs: nowMs)
                    dispatchIfPossible()
                    return
                }
                let nextCursorKey = output.nextCursorKey ?? job.cursorKey
                let nextScopeCursors = output.nextScopeCursors ?? job.scopeCursors
                let nextScopes: Set<String> = {
                    if let updated = output.nextScopeCursors, !updated.isEmpty {
                        return Set(updated.keys)
                    }
                    return job.scopeSet
                }()
                let nextPageJob = PendingJob(
                    syncKind: job.syncKind,
                    trigger: job.trigger,
                    priority: job.priority,
                    scopeSet: nextScopes,
                    cursorKey: nextCursorKey,
                    scopeCursors: nextScopeCursors,
                    batchable: false,
                    isForeground: job.isForeground,
                    generationTag: job.generationTag,
                    maxRetriesOverride: job.maxRetriesOverride,
                    sessionEpoch: epoch,
                    enqueuedAtMs: nowMs,
                    notBeforeMs: nowMs,
                    retryCount: 0,
                    pageIndex: pagesExecuted,
                    accumulatedReturnedEvents: totalEvents,
                    coalescedCount: job.coalescedCount,
                    isFollowUp: job.isFollowUp,
                    dirtyFollowUp: job.dirtyFollowUp,
                    executor: job.executor,
                    waiters: job.waiters
                )
                job.waiters.removeAll()
                job.dirtyFollowUp = nil
                totalPaginationResubmissions += 1
                pendingQueue.append(nextPageJob)
                dispatchIfPossible()
                return
            }

            // Flight reached terminal success — resolve all awaiting callers.
            let executedScopes = job.normalizedScopes
            for waiter in job.waiters {
                let outcome = SyncJobOutcome(
                    syncKind: job.syncKind,
                    trigger: job.trigger,
                    scopesExecuted: executedScopes,
                    returnedEvents: totalEvents,
                    httpStatus: output.httpStatus,
                    queueWaitMs: flight.queueWaitMs,
                    coalescedCount: job.coalescedCount,
                    retryCount: job.retryCount,
                    pagesExecuted: pagesExecuted,
                    wasCoalesced: waiter.wasCoalesced,
                    sessionEpoch: epoch,
                    payload: output.payload
                )
                waiter.continuation.resume(returning: outcome)
            }
            job.waiters.removeAll()

            // Rule 3: If marked dirty mid-flight, enqueue exactly ONE follow-up pass after checkpoint settlement.
            enqueueDirtyFollowUpIfNeeded(job: job, nowMs: nowMs)
            dispatchIfPossible()

        case .failure(let error):
            let classification = classifyRetryableError(error)
            if classification.isRateLimited {
                let rawCooldown = classification.retryAfterMs ?? config.minRetryAfterMs
                let flooredCooldown = max(config.minRetryAfterMs, rawCooldown)
                let newOpenUntil = nowMs + flooredCooldown
                if newOpenUntil > circuitOpenUntilMs {
                    circuitOpenUntilMs = newOpenUntil
                }
                totalCircuitBreakerTrips += 1
                scheduleWakeupTimer(delayMs: max(1, circuitOpenUntilMs - nowMs), epoch: epoch)
            }

            let allowedRetries = job.maxRetriesOverride ?? config.maxRetries
            if classification.isRetryable && job.retryCount < allowedRetries {
                let nextAttempt = job.retryCount + 1
                let expMultiplier = Int64(1 << min(nextAttempt - 1, 20))
                let expBackoff = min(config.maxBackoffMs, config.baseBackoffMs * expMultiplier)
                let jitter = max(0, jitterMs(expBackoff))
                let baseDelay: Int64
                if classification.isRateLimited {
                    let retryAfter = max(config.minRetryAfterMs, classification.retryAfterMs ?? config.minRetryAfterMs)
                    baseDelay = max(retryAfter, expBackoff) + jitter
                } else {
                    baseDelay = expBackoff + jitter
                }
                let notBefore = max(
                    nowMs + baseDelay,
                    classification.isRateLimited ? circuitOpenUntilMs : 0
                )

                let retryJob = PendingJob(
                    syncKind: job.syncKind,
                    trigger: job.trigger,
                    priority: job.priority,
                    scopeSet: job.scopeSet,
                    cursorKey: job.cursorKey,
                    scopeCursors: job.scopeCursors,
                    batchable: job.batchable,
                    isForeground: job.isForeground,
                    generationTag: job.generationTag,
                    maxRetriesOverride: job.maxRetriesOverride,
                    sessionEpoch: epoch,
                    enqueuedAtMs: job.enqueuedAtMs,
                    notBeforeMs: notBefore,
                    retryCount: nextAttempt,
                    pageIndex: job.pageIndex,
                    accumulatedReturnedEvents: job.accumulatedReturnedEvents,
                    coalescedCount: job.coalescedCount,
                    isFollowUp: job.isFollowUp,
                    dirtyFollowUp: job.dirtyFollowUp,
                    executor: job.executor,
                    waiters: job.waiters
                )
                job.waiters.removeAll()
                job.dirtyFollowUp = nil
                totalRetries += 1
                pendingQueue.append(retryJob)
                scheduleWakeupTimer(delayMs: max(1, notBefore - nowMs), epoch: epoch)
                dispatchIfPossible()
                return
            }

            // Non-retryable error or retries exhausted.
            failWaiters(job.waiters, error: error)
            job.waiters.removeAll()
            enqueueDirtyFollowUpIfNeeded(job: job, nowMs: nowMs)
            dispatchIfPossible()
        }
    }

    private func enqueueDirtyFollowUpIfNeeded(job: PendingJob, nowMs: Int64) {
        guard let dirty = job.dirtyFollowUp else { return }
        job.dirtyFollowUp = nil
        let followUp = PendingJob(
            syncKind: job.syncKind,
            trigger: dirty.trigger,
            priority: dirty.priority,
            scopeSet: dirty.scopeSet,
            cursorKey: dirty.cursorKey,
            scopeCursors: dirty.scopeCursors,
            batchable: dirty.batchable,
            isForeground: dirty.isForeground,
            generationTag: dirty.generationTag,
            maxRetriesOverride: dirty.maxRetriesOverride,
            sessionEpoch: sessionEpoch,
            enqueuedAtMs: nowMs,
            notBeforeMs: nowMs,
            isFollowUp: true,
            executor: dirty.executor,
            waiters: dirty.waiters
        )
        pendingQueue.append(followUp)
    }

    private func scheduleWakeupTimer(delayMs: Int64, epoch: UInt64) {
        let timerId = UUID()
        let sleepProvider = self.sleepMs
        let task = Task { [weak self] in
            do {
                try await sleepProvider(delayMs)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.onWakeupTimerFired(timerId: timerId, epoch: epoch)
        }
        wakeupTimerTasks[timerId] = task
    }

    private func onWakeupTimerFired(timerId: UUID, epoch: UInt64) {
        wakeupTimerTasks.removeValue(forKey: timerId)
        guard epoch == sessionEpoch else { return }
        dispatchIfPossible()
    }

    private func failWaiters(_ waiters: [Waiter], error: Error) {
        for waiter in waiters {
            waiter.continuation.resume(throwing: error)
        }
    }

    // MARK: - Error Classification

    private func classifyRetryableError(_ error: Error) -> RetryClassification {
        if let retryable = error as? UnifiedSyncRetryableError {
            let status = retryable.statusCode
            let is429 = status == 429
            let parsedHeader = Self.parseRetryAfterMs(
                retryable.retryAfterHeader,
                nowEpochSeconds: wallClockSeconds(),
                floorMs: config.minRetryAfterMs
            )
            let resolvedRetryAfter: Int64? = {
                if let explicit = retryable.retryAfterMs {
                    return max(config.minRetryAfterMs, explicit)
                }
                if let parsedHeader {
                    return parsedHeader
                }
                return is429 ? config.minRetryAfterMs : nil
            }()
            return RetryClassification(
                isRetryable: true,
                isRateLimited: is429,
                statusCode: status,
                retryAfterMs: resolvedRetryAfter
            )
        }

        if error is UnifiedSyncSchedulerError {
            return RetryClassification(isRetryable: false, isRateLimited: false, statusCode: nil, retryAfterMs: nil)
        }

        let apiError: ErmisApiError? = {
            if let direct = error as? ErmisApiError { return direct }
            if let client = error as? ClientError { return client.underlyingError as? ErmisApiError }
            return nil
        }()
        if let apiError {
            let status = apiError.httpStatusCode
            if status == 429 {
                let jsonRetryMs: Int64? = apiError.retryAfterSeconds.flatMap { secs in
                    secs > 0 ? max(config.minRetryAfterMs, Int64(min(secs, 86_400)) * 1_000) : nil
                }
                let retryAfter = jsonRetryMs ?? Self.parseRetryAfterMs(
                    apiError.retryAfterHeader,
                    nowEpochSeconds: wallClockSeconds(),
                    floorMs: config.minRetryAfterMs
                ) ?? config.minRetryAfterMs
                return RetryClassification(
                    isRetryable: true,
                    isRateLimited: true,
                    statusCode: 429,
                    retryAfterMs: retryAfter
                )
            }
            if status == 408 || (500...599).contains(status) {
                return RetryClassification(
                    isRetryable: true,
                    isRateLimited: false,
                    statusCode: status,
                    retryAfterMs: nil
                )
            }
            return RetryClassification(
                isRetryable: false,
                isRateLimited: false,
                statusCode: status,
                retryAfterMs: nil
            )
        }

        let urlError: URLError? = {
            if let direct = error as? URLError { return direct }
            if let client = error as? ClientError { return client.underlyingError as? URLError }
            return nil
        }()
        if let urlError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .badServerResponse:
                return RetryClassification(isRetryable: true, isRateLimited: false, statusCode: nil, retryAfterMs: nil)
            default:
                // Offline (`notConnectedToInternet`) & `cancelled` fail fast instead of spinning backoff.
                return RetryClassification(isRetryable: false, isRateLimited: false, statusCode: nil, retryAfterMs: nil)
            }
        }

        return RetryClassification(isRetryable: false, isRateLimited: false, statusCode: nil, retryAfterMs: nil)
    }
}

// MARK: - #12-audit Post-Join Sync Audit Policy

/// Inputs required to evaluate whether a background post-External-Join `scope_sync` may be
/// safely deferred (`#12-audit`, Cross-Platform Client Contract §3).
public struct PostJoinSyncEligibilityInput: Equatable, Sendable {
    public let cid: String
    public let isBulkBackgroundJoin: Bool
    public let isForeground: Bool
    public let isHistorical: Bool
    public let isRetiredAdmittedRejoin: Bool
    public let isWebSocketConnectedAtJoinStart: Bool
    public let isWebSocketConnectedAtJoinComplete: Bool
    public let webSocketDisconnectedDuringJoin: Bool
    public let acceptanceCursor: ExternalJoinAcceptanceCursorPayload?

    public init(
        cid: String,
        isBulkBackgroundJoin: Bool,
        isForeground: Bool,
        isHistorical: Bool,
        isRetiredAdmittedRejoin: Bool,
        isWebSocketConnectedAtJoinStart: Bool,
        isWebSocketConnectedAtJoinComplete: Bool,
        webSocketDisconnectedDuringJoin: Bool,
        acceptanceCursor: ExternalJoinAcceptanceCursorPayload?
    ) {
        self.cid = cid
        self.isBulkBackgroundJoin = isBulkBackgroundJoin
        self.isForeground = isForeground
        self.isHistorical = isHistorical
        self.isRetiredAdmittedRejoin = isRetiredAdmittedRejoin
        self.isWebSocketConnectedAtJoinStart = isWebSocketConnectedAtJoinStart
        self.isWebSocketConnectedAtJoinComplete = isWebSocketConnectedAtJoinComplete
        self.webSocketDisconnectedDuringJoin = webSocketDisconnectedDuringJoin
        self.acceptanceCursor = acceptanceCursor
    }
}

/// Reason explaining why `PostJoinSyncAuditPolicy` permitted or forbade skipping immediate post-join sync.
public enum PostJoinSyncDecisionReason: String, Equatable, Sendable {
    case eligibleBackgroundSkip = "eligible_background_skip"
    case notBulkBackground = "not_bulk_background"
    case foregroundChannel = "foreground_channel"
    case historicalRecovery = "historical_recovery"
    case retiredAdmittedRejoin = "retired_admitted_rejoin"
    case webSocketDisconnectedAtStart = "ws_disconnected_at_start"
    case webSocketDisconnectedAtComplete = "ws_disconnected_at_complete"
    case webSocketDisconnectedDuringJoin = "ws_disconnected_during_join"
    case missingOrInvalidAcceptanceCursor = "missing_or_invalid_acceptance_cursor"
}

/// Policy outcome for `evaluateSkipBackgroundPostJoinSync`.
public struct PostJoinSyncDecision: Equatable, Sendable {
    public let shouldSkipImmediateSync: Bool
    /// Always `true` until a durable `e2ee_scope_sync` succeeds for the scope.
    public let needsCatchup: Bool
    public let reason: PostJoinSyncDecisionReason
    public let recommendedPriority: SyncPriority
}

/// Hint derived from global `/sync` or channel metadata indicating outbox delivery delay `> 2s`
/// (Scenario 4 of `#12-audit`).
public struct OutboxLagHint: Equatable, Sendable {
    public let serverMlsEpoch: UInt64?
    public let localMlsEpoch: UInt64?
    public let serverLastMessageAtMicros: Int64?
    public let expandedOverlapMs: Int64

    public init(
        serverMlsEpoch: UInt64? = nil,
        localMlsEpoch: UInt64? = nil,
        serverLastMessageAtMicros: Int64? = nil,
        expandedOverlapMs: Int64 = 15_000
    ) {
        self.serverMlsEpoch = serverMlsEpoch
        self.localMlsEpoch = localMlsEpoch
        self.serverLastMessageAtMicros = serverLastMessageAtMicros
        self.expandedOverlapMs = min(max(expandedOverlapMs, ExternalJoinAcceptanceCursorPayload.defaultOverlapMs), ExternalJoinAcceptanceCursorPayload.maxOverlapMs)
    }

    public var indicatesEpochLag: Bool {
        guard let serverMlsEpoch, let localMlsEpoch else { return false }
        return serverMlsEpoch > localMlsEpoch
    }
}

/// Action returned when a live WS message or commit arrives at an epoch strictly ahead of local state
/// (Scenario 3 of `#12-audit`).
public enum ConcurrentEpochJumpAction: Equatable, Sendable {
    case allowDecrypt
    case scheduleSyncBeforeDecrypt(priority: SyncPriority)

    public var shouldScheduleSync: Bool {
        if case .scheduleSyncBeforeDecrypt = self { return true }
        return false
    }
}

/// Action returned when cross-checking local state against `/sync` / channel metadata (`mls_epoch`,
/// `last_message_at`) for outbox delivery lag `> 2s` (Scenario 4 of `#12-audit`).
public enum MetadataDriftAction: Equatable, Sendable {
    case inSync
    case needsCatchup(priority: SyncPriority, rewindCursor: ScopeSyncCursorPayload?)
}

/// Pure, cross-platform-identical `#12-audit` safety policy (`B07`, Spec §4 & Contract §3).
///
/// Enforces identical invariants across Web TS, `uhm-web-rs`, Android, and iOS:
/// 1. Background skip is permitted ONLY when bulk background join is active, channel is not
///    foreground, not historical, not a retired-admitted rejoin, WS stayed connected continuously
///    from join start through completion, AND a valid server-authored `acceptance_cursor` exists.
/// 2. Background skip ALWAYS sets `needs_catchup = true` and persists a server-anchored safe cursor
///    bounded by membership entitlement (never local device clock).
/// 3. Concurrent commit (`epoch N+2` received while local is `N+1`) defers decryption and
///    immediately schedules sync at `P1` (foreground) / `P2` (background).
/// 4. Outbox delivery delay `> 2s` detected via `channel.mls_epoch` or `last_message_at` marks
///    `needs_catchup = true` and rewinds safely within the current membership boundary.
public enum PostJoinSyncAuditPolicy {
    /// Evaluates whether immediate post-External-Join `scope_sync` may be skipped in background.
    public static func evaluateSkipBackgroundPostJoinSync(
        _ input: PostJoinSyncEligibilityInput
    ) -> PostJoinSyncDecision {
        if !input.isWebSocketConnectedAtJoinStart {
            return PostJoinSyncDecision(
                shouldSkipImmediateSync: false,
                needsCatchup: true,
                reason: .webSocketDisconnectedAtStart,
                recommendedPriority: input.isForeground ? .p1High : .p2Normal
            )
        }
        if !input.isWebSocketConnectedAtJoinComplete {
            return PostJoinSyncDecision(
                shouldSkipImmediateSync: false,
                needsCatchup: true,
                reason: .webSocketDisconnectedAtComplete,
                recommendedPriority: input.isForeground ? .p1High : .p2Normal
            )
        }
        if input.webSocketDisconnectedDuringJoin {
            return PostJoinSyncDecision(
                shouldSkipImmediateSync: false,
                needsCatchup: true,
                reason: .webSocketDisconnectedDuringJoin,
                recommendedPriority: input.isForeground ? .p1High : .p2Normal
            )
        }
        if input.isForeground {
            return PostJoinSyncDecision(
                shouldSkipImmediateSync: false,
                needsCatchup: true,
                reason: .foregroundChannel,
                recommendedPriority: .p1High
            )
        }
        if !input.isBulkBackgroundJoin {
            return PostJoinSyncDecision(
                shouldSkipImmediateSync: false,
                needsCatchup: true,
                reason: .notBulkBackground,
                recommendedPriority: .p2Normal
            )
        }
        if input.isHistorical {
            return PostJoinSyncDecision(
                shouldSkipImmediateSync: false,
                needsCatchup: true,
                reason: .historicalRecovery,
                recommendedPriority: .p2Normal
            )
        }
        if input.isRetiredAdmittedRejoin {
            return PostJoinSyncDecision(
                shouldSkipImmediateSync: false,
                needsCatchup: true,
                reason: .retiredAdmittedRejoin,
                recommendedPriority: .p2Normal
            )
        }
        guard input.acceptanceCursor?.overlapAnchorCursor() != nil else {
            return PostJoinSyncDecision(
                shouldSkipImmediateSync: false,
                needsCatchup: true,
                reason: .missingOrInvalidAcceptanceCursor,
                recommendedPriority: .p2Normal
            )
        }
        return PostJoinSyncDecision(
            shouldSkipImmediateSync: true,
            needsCatchup: true,
            reason: .eligibleBackgroundSkip,
            recommendedPriority: .p2Normal
        )
    }

    /// Computes a server-anchored safe post-join catch-up cursor using pure 64-bit integer UTC
    /// microsecond arithmetic (zero local device clock usage).
    ///
    /// - Preserves any valid earlier in-membership saved cursor (`existingSavedCursor >= membershipCursor`).
    /// - Applies `outboxLagHint` rewind when outbox delivery delay exceeds the default `2000ms` overlap.
    /// - Never rewinds before `membershipCursor` so pre-membership history is never replayed.
    public static func computeSafePostJoinCursor(
        acceptanceCursor: ExternalJoinAcceptanceCursorPayload?,
        membershipCursor: ScopeSyncCursorPayload?,
        existingSavedCursor: ScopeSyncCursorPayload? = nil,
        outboxLagHint: OutboxLagHint? = nil
    ) -> ScopeSyncCursorPayload? {
        let overlapAnchor = acceptanceCursor?.overlapAnchorCursor()
        var candidate: ScopeSyncCursorPayload? = overlapAnchor

        // If we already have an earlier saved cursor inside the current membership window, preserve it.
        if let existing = existingSavedCursor, parseMicros(existing) != nil {
            let withinMembership = membershipCursor.map { !($0.isStrictlyAfter(existing)) } ?? true
            if withinMembership {
                if let current = candidate {
                    if current.isStrictlyAfter(existing) {
                        candidate = existing
                    }
                } else {
                    candidate = existing
                }
            }
        }

        if candidate == nil {
            candidate = membershipCursor
        }

        guard var resolved = candidate, var resolvedMicros = parseMicros(resolved) else {
            return membershipCursor
        }

        // Scenario 4: Outbox delivery delay > 2s rewind (bounded below by membershipCursor).
        if let lagHint = outboxLagHint {
            let timestampLag: Bool = {
                guard let serverLastMsgMicros = lagHint.serverLastMessageAtMicros else { return false }
                return serverLastMsgMicros > resolvedMicros || resolvedMicros > serverLastMsgMicros
            }()
            if lagHint.indicatesEpochLag || timestampLag {
                let overlapMicros = lagHint.expandedOverlapMs * 1_000
                var targetMicros: Int64
                if let serverLastMsgMicros = lagHint.serverLastMessageAtMicros {
                    let anchorMicros = min(resolvedMicros, serverLastMsgMicros)
                    targetMicros = max(0, anchorMicros - overlapMicros)
                } else if let membershipCursor, let membershipMicros = parseMicros(membershipCursor) {
                    // Epoch lag without explicit timestamp hint: safely step back to membership boundary
                    // (or expanded overlap if no membership floor was supplied).
                    targetMicros = min(membershipMicros, max(0, resolvedMicros - overlapMicros))
                } else {
                    targetMicros = max(0, resolvedMicros - overlapMicros)
                }
                if targetMicros < resolvedMicros,
                   let formatted = ScopeSyncCursorPayload.formatRFC3339Micros(totalMicros: targetMicros) {
                    resolved = ScopeSyncCursorPayload(
                        createdAt: formatted,
                        eventId: ExternalJoinAcceptanceCursorPayload.zeroEventId
                    )
                    resolvedMicros = targetMicros
                }
            }
        }

        // Entitlement floor: never rewind before the current membership boundary on re-invite.
        if let membershipCursor,
           let membershipMicros = parseMicros(membershipCursor),
           membershipMicros > resolvedMicros || membershipCursor.isStrictlyAfter(resolved) {
            return membershipCursor
        }

        return resolved
    }

    /// Scenario 3: Detects a concurrent commit jump (`incomingEpoch > localEpoch`) on live WS
    /// and schedules `e2ee_scope_sync` at `P1` (foreground) / `P2` (background) BEFORE decrypting.
    public static func evaluateConcurrentEpochJump(
        localEpoch: UInt64,
        incomingEpoch: UInt64,
        isForeground: Bool
    ) -> ConcurrentEpochJumpAction {
        guard incomingEpoch > localEpoch else {
            return .allowDecrypt
        }
        return .scheduleSyncBeforeDecrypt(priority: isForeground ? .p1High : .p2Normal)
    }

    /// Scenario 4: Cross-checks local epoch and synced cursor against `/sync` / channel metadata
    /// (`channel.mls_epoch`, `last_message_at`) to detect outbox delivery lag exceeding `overlap_ms`.
    public static func evaluateMetadataDrift(
        localEpoch: UInt64,
        serverMlsEpoch: UInt64?,
        savedCursor: ScopeSyncCursorPayload?,
        serverLastMessageAt: Date?,
        membershipCursor: ScopeSyncCursorPayload?,
        acceptanceCursor: ExternalJoinAcceptanceCursorPayload? = nil,
        isForeground: Bool,
        expandedOverlapMs: Int64 = 15_000
    ) -> MetadataDriftAction {
        let epochBehind = serverMlsEpoch.map { $0 > localEpoch } ?? false
        let serverLastMessageMicros = serverLastMessageAt.map { date -> Int64 in
            Int64((date.timeIntervalSince1970 * 1_000_000.0).rounded())
        }
        let savedMicros = savedCursor.flatMap(parseMicros)
        let lastMessageAhead: Bool = {
            guard let serverLastMessageMicros else { return false }
            guard let savedMicros else { return true }
            return serverLastMessageMicros > savedMicros
        }()

        guard epochBehind || lastMessageAhead else {
            return .inSync
        }

        let hint = OutboxLagHint(
            serverMlsEpoch: serverMlsEpoch,
            localMlsEpoch: localEpoch,
            serverLastMessageAtMicros: serverLastMessageMicros,
            expandedOverlapMs: expandedOverlapMs
        )
        let rewindCursor = computeSafePostJoinCursor(
            acceptanceCursor: acceptanceCursor,
            membershipCursor: membershipCursor,
            existingSavedCursor: savedCursor,
            outboxLagHint: hint
        )
        return .needsCatchup(
            priority: isForeground ? .p1High : .p2Normal,
            rewindCursor: rewindCursor
        )
    }

    static func parseMicros(_ cursor: ScopeSyncCursorPayload) -> Int64? {
        guard let parsed = ScopeSyncCursorPayload.parseRFC3339Timestamp(cursor.createdAt),
              parsed.seconds >= 0,
              UInt64(parsed.seconds) <= ScopeSyncCursorPayload.maxValidRFC3339EpochSeconds else {
            return nil
        }
        return parsed.seconds * 1_000_000 + Int64(parsed.nanoseconds / 1_000)
    }
}
