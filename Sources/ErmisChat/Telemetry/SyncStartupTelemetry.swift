//
// Copyright 2026 Ermis Inc.
//

import CryptoKit
import Foundation

// MARK: - Canonical CP05_5 Telemetry Enums

/// Canonical sync transport kind (`CP05_5` Section 2.1).
public enum SyncTelemetryKind: String, Codable, CaseIterable, Hashable, Sendable {
    case globalSync = "global_sync"
    case channelSync = "channel_sync"
    case e2eeScopeSync = "e2ee_scope_sync"
}

/// Canonical trigger that initiated a sync call (`CP05_5` Section 2.1).
public enum SyncTelemetryTrigger: String, Codable, CaseIterable, Hashable, Sendable {
    case coldLogin = "cold_login"
    case warmReload = "warm_reload"
    case websocketReconnect = "websocket_reconnect"
    case pushNotification = "push_notification"
    case channelOpen = "channel_open"
    case sendBlocked = "send_blocked"
    case channelGap = "channel_gap"
    case postExternalJoin = "post_external_join"
    case manualRefresh = "manual_refresh"
    case periodicPoll = "periodic_poll"
}

/// Canonical terminal outcome of a sync call (`CP05_5` Section 2.1).
public enum SyncTelemetryResult: String, Codable, CaseIterable, Hashable, Sendable {
    case success
    case error
    case cancelled
    case coalesced
}

/// Canonical startup phase identifiers (`CP05_5` Section 2.2).
public enum StartupPhase: String, Codable, CaseIterable, Hashable, Sendable {
    case auth
    case channelQuery = "channel_query"
    case wasmOrNativeInit = "wasm_or_native_init"
    case groupInfo = "group_info"
    case externalJoin = "external_join"
    case receipt
    case scopeSync = "scope_sync"
    case firstChannelReady = "first_channel_ready"
    case firstSendReady = "first_send_ready"
}

/// Storage/lifecycle mode of the current startup session (`CP05_5` Section 3).
public enum SyncStartupSessionMode: String, Codable, CaseIterable, Hashable, Sendable {
    case cold
    case warm
    case reconnect
    case unknown
}

// MARK: - Telemetry Records & Snapshots

/// Exact 14-field sync call telemetry record (`CP05_5` Section 2.1).
///
/// Never includes message content, ciphertext, JWT/tokens, private keys, PINs,
/// user IDs, channel IDs, group IDs, or any PII.
public struct SyncCallTelemetryRecord: Codable, Equatable, Sendable {
    public let syncKind: SyncTelemetryKind
    public let trigger: SyncTelemetryTrigger
    public let scopeCount: Int
    public let queueWaitMs: Int
    public let httpRttMs: Int
    public let cryptoApplyMs: Int
    public let dbPersistMs: Int
    public let durationMs: Int
    public let coalescedCount: Int
    public let retryCount: Int
    public let httpStatus: Int?
    public let result: SyncTelemetryResult
    public let returnedEvents: Int
    public let duplicateOfInflight: Bool

    public init(
        syncKind: SyncTelemetryKind,
        trigger: SyncTelemetryTrigger,
        scopeCount: Int,
        queueWaitMs: Int,
        httpRttMs: Int,
        cryptoApplyMs: Int,
        dbPersistMs: Int,
        durationMs: Int,
        coalescedCount: Int,
        retryCount: Int,
        httpStatus: Int?,
        result: SyncTelemetryResult,
        returnedEvents: Int,
        duplicateOfInflight: Bool
    ) {
        self.syncKind = syncKind
        self.trigger = trigger
        self.scopeCount = max(0, scopeCount)
        self.queueWaitMs = max(0, queueWaitMs)
        self.httpRttMs = max(0, httpRttMs)
        self.cryptoApplyMs = max(0, cryptoApplyMs)
        self.dbPersistMs = max(0, dbPersistMs)
        self.durationMs = max(0, durationMs)
        self.coalescedCount = max(0, coalescedCount)
        self.retryCount = max(0, retryCount)
        self.httpStatus = httpStatus
        self.result = result
        self.returnedEvents = max(0, returnedEvents)
        self.duplicateOfInflight = duplicateOfInflight
    }

    public enum CodingKeys: String, CodingKey {
        case syncKind = "sync_kind"
        case trigger
        case scopeCount = "scope_count"
        case queueWaitMs = "queue_wait_ms"
        case httpRttMs = "http_rtt_ms"
        case cryptoApplyMs = "crypto_apply_ms"
        case dbPersistMs = "db_persist_ms"
        case durationMs = "duration_ms"
        case coalescedCount = "coalesced_count"
        case retryCount = "retry_count"
        case httpStatus = "http_status"
        case result
        case returnedEvents = "returned_events"
        case duplicateOfInflight = "duplicate_of_inflight"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(syncKind, forKey: .syncKind)
        try container.encode(trigger, forKey: .trigger)
        try container.encode(scopeCount, forKey: .scopeCount)
        try container.encode(queueWaitMs, forKey: .queueWaitMs)
        try container.encode(httpRttMs, forKey: .httpRttMs)
        try container.encode(cryptoApplyMs, forKey: .cryptoApplyMs)
        try container.encode(dbPersistMs, forKey: .dbPersistMs)
        try container.encode(durationMs, forKey: .durationMs)
        try container.encode(coalescedCount, forKey: .coalescedCount)
        try container.encode(retryCount, forKey: .retryCount)
        if let httpStatus {
            try container.encode(httpStatus, forKey: .httpStatus)
        } else {
            try container.encodeNil(forKey: .httpStatus)
        }
        try container.encode(result, forKey: .result)
        try container.encode(returnedEvents, forKey: .returnedEvents)
        try container.encode(duplicateOfInflight, forKey: .duplicateOfInflight)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        syncKind = try container.decode(SyncTelemetryKind.self, forKey: .syncKind)
        trigger = try container.decode(SyncTelemetryTrigger.self, forKey: .trigger)
        scopeCount = try container.decode(Int.self, forKey: .scopeCount)
        queueWaitMs = try container.decode(Int.self, forKey: .queueWaitMs)
        httpRttMs = try container.decode(Int.self, forKey: .httpRttMs)
        cryptoApplyMs = try container.decode(Int.self, forKey: .cryptoApplyMs)
        dbPersistMs = try container.decode(Int.self, forKey: .dbPersistMs)
        durationMs = try container.decode(Int.self, forKey: .durationMs)
        coalescedCount = try container.decode(Int.self, forKey: .coalescedCount)
        retryCount = try container.decode(Int.self, forKey: .retryCount)
        httpStatus = try container.decodeIfPresent(Int.self, forKey: .httpStatus)
        result = try container.decode(SyncTelemetryResult.self, forKey: .result)
        returnedEvents = try container.decode(Int.self, forKey: .returnedEvents)
        duplicateOfInflight = try container.decode(Bool.self, forKey: .duplicateOfInflight)
    }
}

/// Individual startup phase span relative to startup session `t0` (`CP05_5` Section 2.2).
public struct StartupPhaseSpanRecord: Codable, Equatable, Sendable {
    public let phase: StartupPhase
    public let startMs: Int
    public let endMs: Int
    public let durationMs: Int

    public init(phase: StartupPhase, startMs: Int, endMs: Int, durationMs: Int) {
        self.phase = phase
        let clampedStart = max(0, startMs)
        let clampedEnd = max(clampedStart, endMs)
        self.startMs = clampedStart
        self.endMs = clampedEnd
        self.durationMs = max(0, durationMs)
    }

    public enum CodingKeys: String, CodingKey {
        case phase
        case startMs = "start_ms"
        case endMs = "end_ms"
        case durationMs = "duration_ms"
    }
}

/// Aggregated startup summary for a single phase across all spans in the current session.
///
/// Maintained incrementally so accuracy is preserved even if older individual spans are
/// evicted from the bounded `startup_spans` ring buffer.
public struct StartupPhaseSummary: Codable, Equatable, Sendable {
    public let startMs: Int
    public let endMs: Int
    public let durationMs: Int
    public let cumulativeMs: Int
    public let count: Int

    public init(startMs: Int, endMs: Int, durationMs: Int, cumulativeMs: Int, count: Int) {
        self.startMs = max(0, startMs)
        self.endMs = max(self.startMs, endMs)
        self.durationMs = max(0, durationMs)
        self.cumulativeMs = max(0, cumulativeMs)
        self.count = max(0, count)
    }

    public enum CodingKeys: String, CodingKey {
        case startMs = "start_ms"
        case endMs = "end_ms"
        case durationMs = "duration_ms"
        case cumulativeMs = "cumulative_ms"
        case count
    }
}

/// Exportable point-in-time snapshot of sync & startup telemetry.
public struct SyncStartupTelemetrySnapshot: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let sessionMode: SyncStartupSessionMode
    public let syncEventCapacity: Int
    public let startupSpanCapacity: Int
    public let droppedSyncEvents: Int
    public let droppedStartupSpans: Int
    public let syncEvents: [SyncCallTelemetryRecord]
    public let startupSpans: [StartupPhaseSpanRecord]
    public let phaseSummary: [String: StartupPhaseSummary]

    public enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case sessionMode = "session_mode"
        case syncEventCapacity = "sync_event_capacity"
        case startupSpanCapacity = "startup_span_capacity"
        case droppedSyncEvents = "dropped_sync_events"
        case droppedStartupSpans = "dropped_startup_spans"
        case syncEvents = "sync_events"
        case startupSpans = "startup_spans"
        case phaseSummary = "phase_summary"
    }
}

/// Event delivered to opt-in telemetry observers.
public enum SyncStartupTelemetryEvent: Equatable, Sendable {
    case syncCall(SyncCallTelemetryRecord)
    case startupSpan(StartupPhaseSpanRecord)
}

// MARK: - Bounded O(1) Ring Buffer

private struct BoundedRingBuffer<Element> {
    let capacity: Int
    private var storage: [Element?]
    private var head: Int = 0
    private(set) var count: Int = 0
    private(set) var droppedCount: Int = 0

    init(capacity: Int) {
        let safeCapacity = max(1, capacity)
        self.capacity = safeCapacity
        self.storage = Array(repeating: nil, count: safeCapacity)
    }

    mutating func append(_ element: Element) {
        if count < capacity {
            let tail = (head + count) % capacity
            storage[tail] = element
            count += 1
        } else {
            storage[head] = element
            head = (head + 1) % capacity
            droppedCount += 1
        }
    }

    mutating func removeAll() {
        storage = Array(repeating: nil, count: capacity)
        head = 0
        count = 0
        droppedCount = 0
    }

    var elements: [Element] {
        guard count > 0 else { return [] }
        var result: [Element] = []
        result.reserveCapacity(count)
        for offset in 0..<count {
            let index = (head + offset) % capacity
            if let element = storage[index] {
                result.append(element)
            }
        }
        return result
    }
}

// MARK: - Active Span & Sync Call Handles

/// Idempotent token representing an active startup phase span.
public final class StartupPhaseToken: @unchecked Sendable {
    private let lock = NSLock()
    private weak var telemetry: SyncStartupTelemetry?
    private let phase: StartupPhase
    private let sessionId: UUID
    private let startedAtMs: Double
    private var ended = false

    init(telemetry: SyncStartupTelemetry, phase: StartupPhase, sessionId: UUID, startedAtMs: Double) {
        self.telemetry = telemetry
        self.phase = phase
        self.sessionId = sessionId
        self.startedAtMs = startedAtMs
    }

    /// Ends the span and records it into telemetry. Safe to call multiple times (only the first call records).
    public func end() {
        lock.lock()
        guard !ended else {
            lock.unlock()
            return
        }
        ended = true
        let telemetry = self.telemetry
        self.telemetry = nil
        lock.unlock()

        telemetry?.completeStartupPhase(
            phase: phase,
            sessionId: sessionId,
            startedAtMs: startedAtMs
        )
    }
}

/// Thread-safe handle tracking one in-flight sync call from initiation through completion.
///
/// Guarantees in-flight key cleanup via both explicit `releaseInFlight()` / `finish(...)`
/// and `deinit`, so errors, cancellations, or abandoned callbacks never leak in-flight state.
public final class SyncCallHandle: @unchecked Sendable {
    private let lock = NSLock()
    private weak var telemetry: SyncStartupTelemetry?
    public let syncKind: SyncTelemetryKind
    public let trigger: SyncTelemetryTrigger
    public let scopeCount: Int
    public let duplicateOfInflight: Bool
    private let inFlightKey: String
    private let startedAtMs: Double
    private var inFlightReleased = false
    private var finished = false

    private var queueWaitMs: Double = 0
    private var httpRttMs: Double = 0
    private var cryptoApplyMs: Double = 0
    private var dbPersistMs: Double = 0
    private var coalescedCount: Int
    private var retryCount: Int = 0
    private var httpStatus: Int?

    init(
        telemetry: SyncStartupTelemetry,
        syncKind: SyncTelemetryKind,
        trigger: SyncTelemetryTrigger,
        scopeCount: Int,
        inFlightKey: String,
        duplicateOfInflight: Bool,
        startedAtMs: Double,
        coalescedCount: Int
    ) {
        self.telemetry = telemetry
        self.syncKind = syncKind
        self.trigger = trigger
        self.scopeCount = max(0, scopeCount)
        self.inFlightKey = inFlightKey
        self.duplicateOfInflight = duplicateOfInflight
        self.startedAtMs = startedAtMs
        self.coalescedCount = max(0, coalescedCount)
    }

    deinit {
        releaseInFlight()
    }

    /// Releases the in-flight key reference early (e.g. once the HTTP transport finishes,
    /// before background crypto/DB drain settles). Idempotent.
    public func releaseInFlight() {
        lock.lock()
        guard !inFlightReleased else {
            lock.unlock()
            return
        }
        inFlightReleased = true
        let telemetry = self.telemetry
        let key = self.inFlightKey
        lock.unlock()

        telemetry?.decrementInFlight(forKey: key)
    }

    public func setQueueWaitMs(_ ms: Double) {
        lock.lock()
        queueWaitMs = max(0, ms)
        lock.unlock()
    }

    public func addHttpRttMs(_ ms: Double) {
        lock.lock()
        httpRttMs += max(0, ms)
        lock.unlock()
    }

    public func addCryptoApplyMs(_ ms: Double) {
        lock.lock()
        cryptoApplyMs += max(0, ms)
        lock.unlock()
    }

    public func addDbPersistMs(_ ms: Double) {
        lock.lock()
        dbPersistMs += max(0, ms)
        lock.unlock()
    }

    public func setRetryCount(_ count: Int) {
        lock.lock()
        retryCount = max(0, count)
        lock.unlock()
    }

    public func addCoalescedCount(_ count: Int) {
        guard count > 0 else { return }
        lock.lock()
        coalescedCount += count
        lock.unlock()
    }

    public func setHttpStatus(_ status: Int?) {
        lock.lock()
        if let status {
            httpStatus = status
        }
        lock.unlock()
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    /// Finalizes the sync call and emits a single 14-field record. Idempotent.
    @discardableResult
    public func finish(
        result: SyncTelemetryResult,
        returnedEvents: Int = 0,
        httpStatus overrideStatus: Int? = nil
    ) -> SyncCallTelemetryRecord? {
        releaseInFlight()

        lock.lock()
        guard !finished else {
            lock.unlock()
            return nil
        }
        finished = true
        let telemetry = self.telemetry
        let nowMs = telemetry?.nowMs() ?? startedAtMs
        let elapsedMs = max(0, Int((nowMs - startedAtMs).rounded()))
        let resolvedStatus = overrideStatus ?? httpStatus
        let record = SyncCallTelemetryRecord(
            syncKind: syncKind,
            trigger: trigger,
            scopeCount: scopeCount,
            queueWaitMs: Int(queueWaitMs.rounded()),
            httpRttMs: Int(httpRttMs.rounded()),
            cryptoApplyMs: Int(cryptoApplyMs.rounded()),
            dbPersistMs: Int(dbPersistMs.rounded()),
            durationMs: elapsedMs,
            coalescedCount: coalescedCount,
            retryCount: retryCount,
            httpStatus: resolvedStatus,
            result: result,
            returnedEvents: max(0, returnedEvents),
            duplicateOfInflight: duplicateOfInflight
        )
        self.telemetry = nil
        lock.unlock()

        telemetry?.recordSyncCall(record)
        return record
    }
}

// MARK: - Internal Transport Bridge (APIClient <-> Callers)

/// In-memory-only telemetry context attached to `Endpoint.localSyncTelemetryContext`.
/// Never serialized into `Codable` or offline queues.
final class SyncTelemetryRequestContext: @unchecked Sendable {
    private let lock = NSLock()
    let telemetry: SyncStartupTelemetry
    let handle: SyncCallHandle
    let deferRecording: Bool
    private let enqueuedAtMs: Double
    private var hasRecordedFirstHttpStart = false
    private var startedAttempts = 0
    private var recordedRetries = 0
    private var lastHttpStatus: Int?
    private var didRunTransport = false

    init(
        telemetry: SyncStartupTelemetry,
        handle: SyncCallHandle,
        enqueuedAtMs: Double? = nil,
        deferRecording: Bool = false
    ) {
        self.telemetry = telemetry
        self.handle = handle
        self.enqueuedAtMs = enqueuedAtMs ?? telemetry.nowMs()
        self.deferRecording = deferRecording
    }

    func markHttpAttemptStarted() -> Double {
        let now = telemetry.nowMs()
        lock.lock()
        didRunTransport = true
        startedAttempts += 1
        let isFirst = !hasRecordedFirstHttpStart
        if isFirst {
            hasRecordedFirstHttpStart = true
        }
        let retries = max(recordedRetries, max(0, startedAttempts - 1))
        let queueWait = isFirst ? max(0, now - enqueuedAtMs) : nil
        lock.unlock()

        if let queueWait {
            handle.setQueueWaitMs(queueWait)
        }
        handle.setRetryCount(retries)
        return now
    }

    func markRetryOrRequeue() {
        lock.lock()
        recordedRetries += 1
        let retries = max(recordedRetries, max(0, startedAttempts - 1))
        lock.unlock()
        handle.setRetryCount(retries)
    }

    func markHttpAttemptCompleted(startedAtMs: Double, httpStatus: Int?) {
        let now = telemetry.nowMs()
        let rtt = max(0, now - startedAtMs)
        lock.lock()
        if let httpStatus {
            lastHttpStatus = httpStatus
        }
        lock.unlock()

        handle.addHttpRttMs(rtt)
        if let httpStatus {
            handle.setHttpStatus(httpStatus)
        }
    }

    var observedHttpStatus: Int? {
        lock.lock()
        defer { lock.unlock() }
        return lastHttpStatus
    }

    var executedTransport: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didRunTransport
    }

    func completeTransport<Response>(result: Result<Response, Error>) {
        // Release in-flight tracking immediately once the HTTP request terminates so
        // sequential pagination / follow-up requests do not appear as duplicates.
        handle.releaseInFlight()

        let resolvedStatus: Int?
        let outcome: SyncTelemetryResult
        let eventsCount: Int

        switch result {
        case .success(let response):
            outcome = .success
            resolvedStatus = observedHttpStatus
            eventsCount = SyncStartupTelemetry.returnedEventsCount(from: response)
        case .failure(let error):
            outcome = SyncStartupTelemetry.isCancellationError(error) ? .cancelled : .error
            resolvedStatus = observedHttpStatus ?? SyncStartupTelemetry.extractHttpStatusCode(from: error)
            eventsCount = 0
        }

        if let resolvedStatus {
            handle.setHttpStatus(resolvedStatus)
        }
        if !deferRecording {
            handle.finish(result: outcome, returnedEvents: eventsCount, httpStatus: resolvedStatus)
        }
    }

    func completeCancelledBeforeTransport() {
        handle.releaseInFlight()
        if !deferRecording {
            handle.finish(result: .cancelled, returnedEvents: 0, httpStatus: nil)
        }
    }
}

// MARK: - SyncStartupTelemetry Collector

/// Thread-safe, zero-leakage, bounded telemetry collector for CP05_5 sync & startup baselines.
///
/// - Zero default log spam: records stay in bounded in-memory ring buffers and are pushed only
///   to explicitly registered observers.
/// - Safe for Swift 6 concurrency (`@unchecked Sendable` guarded by `NSLock`); observer callbacks
///   are always invoked outside the lock.
public final class SyncStartupTelemetry: @unchecked Sendable {
    public static let defaultSyncEventCapacity = 512
    public static let defaultStartupSpanCapacity = 512
    public static let schemaVersion = 1

    private struct PhaseAccumulator {
        var minStartMs: Int
        var maxEndMs: Int
        var cumulativeMs: Int
        var count: Int

        mutating func merge(startMs: Int, endMs: Int, durationMs: Int) {
            minStartMs = min(minStartMs, startMs)
            maxEndMs = max(maxEndMs, endMs)
            cumulativeMs += max(0, durationMs)
            count += 1
        }

        var summary: StartupPhaseSummary {
            StartupPhaseSummary(
                startMs: minStartMs,
                endMs: maxEndMs,
                durationMs: max(0, maxEndMs - minStartMs),
                cumulativeMs: cumulativeMs,
                count: count
            )
        }
    }

    private let lock = NSLock()
    private let clock: @Sendable () -> Double

    private var syncEventsBuffer: BoundedRingBuffer<SyncCallTelemetryRecord>
    private var startupSpansBuffer: BoundedRingBuffer<StartupPhaseSpanRecord>

    private var sessionId: UUID = UUID()
    private var sessionMode: SyncStartupSessionMode = .unknown
    private var sessionT0Ms: Double
    private var hasExplicitSessionStart = false
    private var phaseAccumulators: [StartupPhase: PhaseAccumulator] = [:]
    private var recordedMilestones: Set<StartupPhase> = []

    /// Reference-counted in-flight keys (`"\(syncKind.rawValue):\(hashedScopeKey)"`).
    private var inFlightCounts: [String: Int] = [:]
    private var inFlightByKind: [SyncTelemetryKind: Int] = [:]

    private var observers: [UUID: @Sendable (SyncStartupTelemetryEvent) -> Void] = [:]

    public init(
        syncEventCapacity: Int = SyncStartupTelemetry.defaultSyncEventCapacity,
        startupSpanCapacity: Int = SyncStartupTelemetry.defaultStartupSpanCapacity,
        clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime * 1000.0 }
    ) {
        self.clock = clock
        self.syncEventsBuffer = BoundedRingBuffer(capacity: syncEventCapacity)
        self.startupSpansBuffer = BoundedRingBuffer(capacity: startupSpanCapacity)
        self.sessionT0Ms = clock()
    }

    /// Current monotonic timestamp in milliseconds from the configured clock.
    public func nowMs() -> Double {
        clock()
    }

    // MARK: - Startup Session & Phase Breakdown (Section 2.2)

    /// Begins a new startup measurement session anchored at `t0 = nowMs()`.
    ///
    /// Resets session-scoped startup spans, phase summaries, and once-per-session milestone
    /// idempotency (`first_channel_ready`, `first_send_ready`). Existing sync call records in
    /// the sync ring buffer are preserved across transitions so reconnect/warm runs remain
    /// observable until `reset()`.
    public func beginStartupSession(mode: SyncStartupSessionMode) {
        let now = clock()
        lock.lock()
        sessionId = UUID()
        sessionMode = mode
        sessionT0Ms = now
        hasExplicitSessionStart = true
        startupSpansBuffer.removeAll()
        phaseAccumulators.removeAll()
        recordedMilestones.removeAll()
        lock.unlock()
    }

    /// Ensures a startup session has been anchored without resetting an already active session.
    /// Useful when auth starts during `login(...)` right before `connectUser(...)`.
    func ensureStartupSessionIfNeeded(mode: SyncStartupSessionMode) {
        let now = clock()
        lock.lock()
        if !hasExplicitSessionStart {
            sessionId = UUID()
            sessionMode = mode
            sessionT0Ms = now
            hasExplicitSessionStart = true
            startupSpansBuffer.removeAll()
            phaseAccumulators.removeAll()
            recordedMilestones.removeAll()
        } else if sessionMode == .unknown && mode != .unknown {
            sessionMode = mode
        }
        lock.unlock()
    }

    /// Current startup session mode (`cold`, `warm`, `reconnect`, `unknown`).
    public var currentSessionMode: SyncStartupSessionMode {
        lock.lock()
        defer { lock.unlock() }
        return sessionMode
    }

    /// Default sync trigger matching the current startup session mode.
    func startupSyncTrigger() -> SyncTelemetryTrigger {
        lock.lock()
        let mode = sessionMode
        lock.unlock()
        switch mode {
        case .cold:
            return .coldLogin
        case .warm:
            return .warmReload
        case .reconnect:
            return .websocketReconnect
        case .unknown:
            return .coldLogin
        }
    }

    /// Starts an overlapping-safe startup phase span and returns an idempotent token.
    public func beginStartupPhase(_ phase: StartupPhase) -> StartupPhaseToken {
        let now = clock()
        lock.lock()
        let activeSessionId = sessionId
        lock.unlock()
        return StartupPhaseToken(
            telemetry: self,
            phase: phase,
            sessionId: activeSessionId,
            startedAtMs: now
        )
    }

    /// Records a once-per-session milestone (`first_channel_ready` or `first_send_ready`)
    /// spanning `[0, now - t0]`. Subsequent calls in the same startup session are no-ops.
    @discardableResult
    public func markStartupMilestone(_ phase: StartupPhase) -> Bool {
        let now = clock()
        let emitted: StartupPhaseSpanRecord?
        let observerList: [@Sendable (SyncStartupTelemetryEvent) -> Void]

        lock.lock()
        if Self.isIdempotentMilestone(phase), recordedMilestones.contains(phase) {
            lock.unlock()
            return false
        }
        let elapsedMs = max(0, Int((now - sessionT0Ms).rounded()))
        let span = StartupPhaseSpanRecord(
            phase: phase,
            startMs: 0,
            endMs: elapsedMs,
            durationMs: elapsedMs
        )
        emitted = appendStartupSpanLocked(span)
        observerList = emitted != nil ? Array(observers.values) : []
        lock.unlock()

        if let emitted {
            notifyObservers(observerList, event: .startupSpan(emitted))
            return true
        }
        return false
    }

    /// Directly records a startup span with explicit relative timestamps (useful for tests/external adapters).
    @discardableResult
    public func recordStartupSpan(phase: StartupPhase, startMs: Int, endMs: Int) -> Bool {
        let clampedStart = max(0, startMs)
        let clampedEnd = max(clampedStart, endMs)
        let span = StartupPhaseSpanRecord(
            phase: phase,
            startMs: clampedStart,
            endMs: clampedEnd,
            durationMs: clampedEnd - clampedStart
        )

        lock.lock()
        let emitted = appendStartupSpanLocked(span)
        let observerList = emitted != nil ? Array(observers.values) : []
        lock.unlock()

        if let emitted {
            notifyObservers(observerList, event: .startupSpan(emitted))
            return true
        }
        return false
    }

    fileprivate func completeStartupPhase(
        phase: StartupPhase,
        sessionId tokenSessionId: UUID,
        startedAtMs: Double
    ) {
        let now = clock()
        lock.lock()
        guard tokenSessionId == sessionId else {
            lock.unlock()
            return
        }
        let startMs = max(0, Int((startedAtMs - sessionT0Ms).rounded()))
        let endMs = max(startMs, Int((now - sessionT0Ms).rounded()))
        let span = StartupPhaseSpanRecord(
            phase: phase,
            startMs: startMs,
            endMs: endMs,
            durationMs: max(0, endMs - startMs)
        )
        let emitted = appendStartupSpanLocked(span)
        let observerList = emitted != nil ? Array(observers.values) : []
        lock.unlock()

        if let emitted {
            notifyObservers(observerList, event: .startupSpan(emitted))
        }
    }

    private static func isIdempotentMilestone(_ phase: StartupPhase) -> Bool {
        phase == .firstChannelReady || phase == .firstSendReady
    }

    private func appendStartupSpanLocked(_ span: StartupPhaseSpanRecord) -> StartupPhaseSpanRecord? {
        if Self.isIdempotentMilestone(span.phase) {
            guard recordedMilestones.insert(span.phase).inserted else {
                return nil
            }
        }
        startupSpansBuffer.append(span)
        if var existing = phaseAccumulators[span.phase] {
            existing.merge(startMs: span.startMs, endMs: span.endMs, durationMs: span.durationMs)
            phaseAccumulators[span.phase] = existing
        } else {
            phaseAccumulators[span.phase] = PhaseAccumulator(
                minStartMs: span.startMs,
                maxEndMs: span.endMs,
                cumulativeMs: span.durationMs,
                count: 1
            )
        }
        return span
    }

    // MARK: - Sync Call Telemetry (Section 2.1)

    /// Begins tracking a sync call and atomically computes `duplicate_of_inflight`.
    public func beginSyncCall(
        syncKind: SyncTelemetryKind,
        trigger: SyncTelemetryTrigger,
        scopeCount: Int,
        scopeKey: String,
        coalescedCount: Int = 0
    ) -> SyncCallHandle {
        let now = clock()
        let key = Self.makeInFlightKey(syncKind: syncKind, scopeKey: scopeKey)

        lock.lock()
        let previous = inFlightCounts[key, default: 0]
        let isDuplicate = previous > 0
        inFlightCounts[key] = previous + 1
        inFlightByKind[syncKind, default: 0] += 1
        lock.unlock()

        return SyncCallHandle(
            telemetry: self,
            syncKind: syncKind,
            trigger: trigger,
            scopeCount: scopeCount,
            inFlightKey: key,
            duplicateOfInflight: isDuplicate,
            startedAtMs: now,
            coalescedCount: coalescedCount
        )
    }

    /// Records a sync call that was coalesced/absorbed without sending a separate HTTP request.
    @discardableResult
    public func recordCoalescedSyncCall(
        syncKind: SyncTelemetryKind,
        trigger: SyncTelemetryTrigger,
        scopeCount: Int,
        scopeKey: String,
        coalescedCount: Int = 1,
        matchAnyInFlightOfSameKind: Bool = false,
        duplicateOverride: Bool? = nil
    ) -> SyncCallTelemetryRecord {
        let key = Self.makeInFlightKey(syncKind: syncKind, scopeKey: scopeKey)

        lock.lock()
        let duplicate: Bool
        if let duplicateOverride {
            duplicate = duplicateOverride || inFlightCounts[key, default: 0] > 0
        } else if inFlightCounts[key, default: 0] > 0 {
            duplicate = true
        } else if matchAnyInFlightOfSameKind {
            duplicate = inFlightByKind[syncKind, default: 0] > 0
        } else {
            duplicate = false
        }
        lock.unlock()

        let record = SyncCallTelemetryRecord(
            syncKind: syncKind,
            trigger: trigger,
            scopeCount: max(0, scopeCount),
            queueWaitMs: 0,
            httpRttMs: 0,
            cryptoApplyMs: 0,
            dbPersistMs: 0,
            durationMs: 0,
            coalescedCount: max(1, coalescedCount),
            retryCount: 0,
            httpStatus: nil,
            result: .coalesced,
            returnedEvents: 0,
            duplicateOfInflight: duplicate
        )
        recordSyncCall(record)
        return record
    }

    /// Checks whether a sync call with the given `(syncKind, scopeKey)` is currently in-flight.
    public func isInFlight(syncKind: SyncTelemetryKind, scopeKey: String) -> Bool {
        let key = Self.makeInFlightKey(syncKind: syncKind, scopeKey: scopeKey)
        lock.lock()
        defer { lock.unlock() }
        return inFlightCounts[key, default: 0] > 0
    }

    /// Current in-flight reference count for testing & diagnostics.
    public var activeInFlightCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return inFlightCounts.values.reduce(0, +)
    }

    fileprivate func decrementInFlight(forKey key: String) {
        lock.lock()
        if let current = inFlightCounts[key] {
            if current <= 1 {
                inFlightCounts.removeValue(forKey: key)
            } else {
                inFlightCounts[key] = current - 1
            }
            if let prefix = key.split(separator: ":", maxSplits: 1).first,
               let kind = SyncTelemetryKind(rawValue: String(prefix)),
               let kindCount = inFlightByKind[kind] {
                if kindCount <= 1 {
                    inFlightByKind.removeValue(forKey: kind)
                } else {
                    inFlightByKind[kind] = kindCount - 1
                }
            }
        }
        lock.unlock()
    }

    fileprivate func recordSyncCall(_ record: SyncCallTelemetryRecord) {
        lock.lock()
        syncEventsBuffer.append(record)
        let observerList = Array(observers.values)
        lock.unlock()

        notifyObservers(observerList, event: .syncCall(record))
    }

    // MARK: - Opt-in Observer & Export API

    @discardableResult
    public func addObserver(
        _ observer: @escaping @Sendable (SyncStartupTelemetryEvent) -> Void
    ) -> UUID {
        let token = UUID()
        lock.lock()
        observers[token] = observer
        lock.unlock()
        return token
    }

    public func removeObserver(_ token: UUID) {
        lock.lock()
        observers.removeValue(forKey: token)
        lock.unlock()
    }

    public func snapshot() -> SyncStartupTelemetrySnapshot {
        lock.lock()
        let mode = sessionMode
        let syncCap = syncEventsBuffer.capacity
        let spanCap = startupSpansBuffer.capacity
        let droppedSync = syncEventsBuffer.droppedCount
        let droppedSpans = startupSpansBuffer.droppedCount
        let syncs = syncEventsBuffer.elements
        let spans = startupSpansBuffer.elements
        var summary: [String: StartupPhaseSummary] = [:]
        summary.reserveCapacity(phaseAccumulators.count)
        for (phase, acc) in phaseAccumulators {
            summary[phase.rawValue] = acc.summary
        }
        lock.unlock()

        return SyncStartupTelemetrySnapshot(
            schemaVersion: Self.schemaVersion,
            sessionMode: mode,
            syncEventCapacity: syncCap,
            startupSpanCapacity: spanCap,
            droppedSyncEvents: droppedSync,
            droppedStartupSpans: droppedSpans,
            syncEvents: syncs,
            startupSpans: spans,
            phaseSummary: summary
        )
    }

    public func exportJSON(prettyPrinted: Bool = false) throws -> Data {
        let snap = snapshot()
        let encoder = JSONEncoder()
        encoder.outputFormatting = prettyPrinted ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try encoder.encode(snap)
    }

    public func exportJSONString(prettyPrinted: Bool = false) throws -> String {
        let data = try exportJSON(prettyPrinted: prettyPrinted)
        return String(decoding: data, as: UTF8.self)
    }

    /// Clears all buffered sync events, startup spans, summaries, milestones, and resets `t0`.
    /// Registered observers remain attached.
    public func reset() {
        let now = clock()
        lock.lock()
        syncEventsBuffer.removeAll()
        startupSpansBuffer.removeAll()
        phaseAccumulators.removeAll()
        recordedMilestones.removeAll()
        inFlightCounts.removeAll()
        inFlightByKind.removeAll()
        sessionId = UUID()
        sessionMode = .unknown
        sessionT0Ms = now
        hasExplicitSessionStart = false
        lock.unlock()
    }

    private func notifyObservers(
        _ observerList: [@Sendable (SyncStartupTelemetryEvent) -> Void],
        event: SyncStartupTelemetryEvent
    ) {
        guard !observerList.isEmpty else { return }
        for observer in observerList {
            observer(event)
        }
    }

    // MARK: - Classification & Privacy-Safe Key Helpers

    private static func makeInFlightKey(syncKind: SyncTelemetryKind, scopeKey: String) -> String {
        "\(syncKind.rawValue):\(scopeKey)"
    }

    /// Computes a deterministic, opaque SHA-256 fingerprint for a set/list of scope IDs.
    /// Raw channel/group IDs are never stored in telemetry records or exported JSON.
    public static func scopeKey<S: Sequence>(for scopes: S) -> String where S.Element == String {
        let normalized = Array(Set(scopes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        guard !normalized.isEmpty else { return "empty" }
        let joined = normalized.joined(separator: "|")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Classifies an SDK `EndpointPath` into a canonical `SyncTelemetryKind`, or `nil` for non-sync endpoints.
    static func classifySyncKind(for path: EndpointPath) -> SyncTelemetryKind? {
        switch path {
        case .sync:
            return .globalSync
        case .e2eSync:
            return classifySyncKind(forRawPath: path.value) ?? .e2eeScopeSync
        case .syncMls, .e2eChannelSync:
            return .channelSync
        case .mlsControl(let rawPath):
            return classifySyncKind(forRawPath: rawPath)
        default:
            return nil
        }
    }

    /// Classifies a normalized HTTP path string into a canonical `SyncTelemetryKind`.
    public static func classifySyncKind(forRawPath rawPath: String) -> SyncTelemetryKind? {
        let trimmed = rawPath
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "?", maxSplits: 1)
            .first
            .map(String.init) ?? ""
        if trimmed == "sync" {
            return .globalSync
        }
        if trimmed == "v1/e2ee/scope_sync" || trimmed == "e2ee/scope_sync" {
            return .e2eeScopeSync
        }
        if (trimmed.hasPrefix("channels/") || trimmed.hasPrefix("v1/e2ee/channels/"))
            && trimmed.hasSuffix("/sync") {
            return .channelSync
        }
        return nil
    }

    static func inferredScopeMetadata(for path: EndpointPath, body: Encodable?) -> (count: Int, key: String) {
        if let e2eBody = body as? E2eSyncRequestBody {
            let keys = Array(e2eBody.cursors.keys)
            return (keys.count, scopeKey(for: keys))
        }
        switch path {
        case .syncMls(let cid), .e2eChannelSync(let cid):
            return (1, scopeKey(for: [cid.rawValue]))
        case .mlsControl(let rawPath):
            let trimmed = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if trimmed.hasSuffix("/sync") {
                return (1, scopeKey(for: [trimmed]))
            }
            return (0, "empty")
        default:
            return (0, "empty")
        }
    }

    static func extractHttpStatusCode(from error: Error) -> Int? {
        if let apiError = error as? ErmisApiError {
            return apiError.httpStatusCode
        }
        if let clientError = error as? ClientError,
           let underlying = clientError.underlyingError {
            return extractHttpStatusCode(from: underlying)
        }
        if let upgradeError = error as? ClientError.ClientUpgradeRequired {
            return upgradeError.payload.code
        }
        return nil
    }

    static func isCancellationError(_ error: Error) -> Bool {
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return true
        }
        if let clientError = error as? ClientError,
           let underlying = clientError.underlyingError {
            return isCancellationError(underlying)
        }
        if case MlsMutationExecutorError.operationCancelled = error {
            return true
        }
        if case UnifiedSyncSchedulerError.sessionCancelled = error {
            return true
        }
        return false
    }

    static func returnedEventsCount(from response: Any) -> Int {
        if let payload = response as? E2eSyncPayload {
            let channelEvents = payload.channels.values.reduce(0) { $0 + $1.events.count }
            let removedEvents = payload.removedChannels?.events.count ?? 0
            return channelEvents + removedEvents
        }
        if let payload = response as? E2eChannelSyncPayload {
            return payload.events.count
        }
        if let payload = response as? MissingEventsPayload {
            return payload.eventPayloads.count
        }
        return 0
    }
}
