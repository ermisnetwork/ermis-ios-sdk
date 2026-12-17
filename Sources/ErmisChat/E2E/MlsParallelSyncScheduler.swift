//
// Copyright 2026 Ermis Inc.
//

import Foundation
import open_mls_ios

// MARK: - Per-Scope Lease Coordinator

/// Strict per-`scopeCid` mutual exclusion coordinator shared across `MlsParallelSyncScheduler`
/// (parallel Stage A decrypt + Stage B serial commit) and `MlsMutationExecutor` (outbound send,
/// Welcome, Commit, realtime decrypt, deletions, and sync barriers).
///
/// Guarantees:
/// - Two operations NEVER touch the same `scopeCid` concurrently.
/// - Independent `scopeCid`s execute in parallel across bounded workers.
/// - Same-scope explicit waiters preserve strict FIFO ordering (matching `MlsMutationExecutor`).
/// - Multi-scope requests and global barriers (`"__all_groups__"`) acquire atomically with zero
///   hold-and-wait deadlock and zero starvation.
/// - `Lease.deinit` releases automatically as a safety net even if a caller throws early.
final class MlsScopeLeaseCoordinator {
    static let globalBarrierScope = "__all_groups__"

    final class Lease {
        let scopeIds: Set<String>
        private let lock = NSLock()
        private var released = false
        private weak var coordinator: MlsScopeLeaseCoordinator?

        fileprivate init(scopeIds: Set<String>, coordinator: MlsScopeLeaseCoordinator) {
            self.scopeIds = scopeIds
            self.coordinator = coordinator
        }

        func release() {
            lock.lock()
            guard !released else {
                lock.unlock()
                return
            }
            released = true
            let owner = coordinator
            coordinator = nil
            lock.unlock()
            owner?.releaseScopes(scopeIds)
        }

        deinit {
            release()
        }
    }

    private final class Waiter {
        let id = UUID()
        let scopeIds: Set<String>
        let isGlobalBarrier: Bool
        let priority: Operation.QueuePriority
        var onGranted: ((Lease) -> Void)?
        var onCancelled: (() -> Void)?

        init(
            scopeIds: Set<String>,
            priority: Operation.QueuePriority,
            onGranted: @escaping (Lease) -> Void,
            onCancelled: (() -> Void)? = nil
        ) {
            self.scopeIds = scopeIds
            self.isGlobalBarrier = scopeIds.contains(MlsScopeLeaseCoordinator.globalBarrierScope)
            self.priority = priority
            self.onGranted = onGranted
            self.onCancelled = onCancelled
        }
    }

    private let lock = NSLock()
    private var heldScopes: Set<String> = []
    private var globalBarrierHeld = false
    private var waiters: [Waiter] = []
    private var isCancelling = false

    /// Invoked outside `lock` whenever an explicit waiter blocks on already-held scope(s).
    /// `MlsParallelSyncScheduler` wires this to flush buffered Stage B commits immediately so
    /// outbound sends, realtime commits, and barriers never incur a 25ms micro-batch delay.
    var onScopeContested: ((Set<String>) -> Void)?

    /// Invoked outside `lock` whenever any scope lease is released so the scheduler can wake
    /// idle workers for queued scopes that were previously leased.
    var onAnyLeaseReleased: (() -> Void)?

    func isScopeHeld(_ scopeId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return globalBarrierHeld || heldScopes.contains(scopeId)
    }

    func heldScopeSnapshot() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return heldScopes
    }

    /// Non-blocking acquisition used by `MlsParallelSyncScheduler` workers.
    /// Fails immediately if the scope is held OR if an explicit FIFO waiter (outbound send,
    /// Commit, Welcome, deletion, or global barrier) is already waiting for it.
    func tryAcquire(scopeIds: Set<String>) -> Lease? {
        guard !scopeIds.isEmpty else { return Lease(scopeIds: [], coordinator: self) }
        let wantsGlobal = scopeIds.contains(Self.globalBarrierScope)
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelling, !globalBarrierHeld else { return nil }
        if wantsGlobal {
            guard heldScopes.isEmpty && waiters.isEmpty else { return nil }
            globalBarrierHeld = true
            heldScopes.formUnion(scopeIds)
            return Lease(scopeIds: scopeIds, coordinator: self)
        }
        guard heldScopes.isDisjoint(with: scopeIds) else { return nil }
        for waiter in waiters {
            if waiter.isGlobalBarrier || !waiter.scopeIds.isDisjoint(with: scopeIds) {
                return nil
            }
        }
        heldScopes.formUnion(scopeIds)
        return Lease(scopeIds: scopeIds, coordinator: self)
    }

    /// Asynchronously acquires `scopeIds` in strict per-scope FIFO order.
    /// Returns a cancellation token UUID for `cancelWaiter(id:)`.
    @discardableResult
    func acquireAsync(
        scopeIds: Set<String>,
        priority: Operation.QueuePriority = .normal,
        onGranted: @escaping (Lease) -> Void,
        onCancelled: (() -> Void)? = nil
    ) -> UUID {
        let normalized = scopeIds.isEmpty ? [Self.globalBarrierScope] : scopeIds
        let wantsGlobal = normalized.contains(Self.globalBarrierScope)

        lock.lock()
        if isCancelling {
            lock.unlock()
            onCancelled?()
            return UUID()
        }

        let canGrantImmediately: Bool
        if globalBarrierHeld {
            canGrantImmediately = false
        } else if wantsGlobal {
            canGrantImmediately = heldScopes.isEmpty && waiters.isEmpty
        } else {
            let overlapsHeld = !heldScopes.isDisjoint(with: normalized)
            let overlapsWaiter = waiters.contains { waiter in
                waiter.isGlobalBarrier || !waiter.scopeIds.isDisjoint(with: normalized)
            }
            canGrantImmediately = !overlapsHeld && !overlapsWaiter
        }

        if canGrantImmediately {
            if wantsGlobal { globalBarrierHeld = true }
            heldScopes.formUnion(normalized)
            let lease = Lease(scopeIds: normalized, coordinator: self)
            lock.unlock()
            onGranted(lease)
            return UUID()
        }

        let waiter = Waiter(
            scopeIds: normalized,
            priority: priority,
            onGranted: onGranted,
            onCancelled: onCancelled
        )
        waiters.append(waiter)
        let contestedScopes: Set<String> = wantsGlobal ? heldScopes : heldScopes.intersection(normalized)
        let contestedHandler = contestedScopes.isEmpty ? nil : onScopeContested
        lock.unlock()

        if let contestedHandler {
            contestedHandler(contestedScopes)
        }
        return waiter.id
    }

    /// Synchronously acquires `scopeIds` on a caller thread outside `MlsMutationExecutor`.
    func acquireBlocking(
        scopeIds: Set<String>,
        priority: Operation.QueuePriority = .normal
    ) throws -> Lease {
        let semaphore = DispatchSemaphore(value: 0)
        let boxLock = NSLock()
        var grantedLease: Lease?
        var cancelled = false

        _ = acquireAsync(
            scopeIds: scopeIds,
            priority: priority,
            onGranted: { lease in
                boxLock.lock()
                grantedLease = lease
                boxLock.unlock()
                semaphore.signal()
            },
            onCancelled: {
                boxLock.lock()
                cancelled = true
                boxLock.unlock()
                semaphore.signal()
            }
        )

        semaphore.wait()
        boxLock.lock()
        let lease = grantedLease
        let wasCancelled = cancelled
        boxLock.unlock()

        if let lease {
            return lease
        }
        if wasCancelled {
            throw MlsMutationExecutorError.operationCancelled
        }
        throw MlsMutationExecutorError.operationCancelled
    }

    func cancelWaiter(id: UUID) {
        var cancelledCallback: (() -> Void)?
        var grants: [(Waiter, Lease)] = []

        lock.lock()
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let removed = waiters.remove(at: idx)
            cancelledCallback = removed.onCancelled
            removed.onGranted = nil
            removed.onCancelled = nil
            grants = drainEligibleWaitersLocked()
        }
        let releaseObserver = onAnyLeaseReleased
        lock.unlock()

        cancelledCallback?()
        for (waiter, lease) in grants {
            waiter.onGranted?(lease)
        }
        releaseObserver?()
    }

    /// Cancels all pending waiters during shutdown/reset and clears cancellation state afterwards.
    func cancelPendingWaiters() {
        lock.lock()
        isCancelling = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()

        for waiter in pending {
            let cb = waiter.onCancelled
            waiter.onGranted = nil
            waiter.onCancelled = nil
            cb?()
        }

        lock.lock()
        isCancelling = false
        lock.unlock()
    }

    private func releaseScopes(_ scopeIds: Set<String>) {
        var grants: [(Waiter, Lease)] = []
        let releaseObserver: (() -> Void)?

        lock.lock()
        if scopeIds.contains(Self.globalBarrierScope) {
            globalBarrierHeld = false
        }
        heldScopes.subtract(scopeIds)
        grants = drainEligibleWaitersLocked()
        releaseObserver = onAnyLeaseReleased
        lock.unlock()

        for (waiter, lease) in grants {
            waiter.onGranted?(lease)
        }
        releaseObserver?()
    }

    /// Scans `waiters` in strict FIFO order, granting every waiter whose scopes do not overlap
    /// either `heldScopes` or any earlier unsatisfied waiter's scopes.
    private func drainEligibleWaitersLocked() -> [(Waiter, Lease)] {
        guard !globalBarrierHeld, !waiters.isEmpty else { return [] }
        var grants: [(Waiter, Lease)] = []
        var remaining: [Waiter] = []
        var blockedScopes: Set<String> = []
        var globalBlocked = false

        for waiter in waiters {
            if globalBarrierHeld || globalBlocked {
                remaining.append(waiter)
                continue
            }
            if waiter.isGlobalBarrier {
                if heldScopes.isEmpty && blockedScopes.isEmpty {
                    globalBarrierHeld = true
                    heldScopes.formUnion(waiter.scopeIds)
                    let lease = Lease(scopeIds: waiter.scopeIds, coordinator: self)
                    grants.append((waiter, lease))
                } else {
                    globalBlocked = true
                    remaining.append(waiter)
                }
                continue
            }
            if heldScopes.isDisjoint(with: waiter.scopeIds) && blockedScopes.isDisjoint(with: waiter.scopeIds) {
                heldScopes.formUnion(waiter.scopeIds)
                let lease = Lease(scopeIds: waiter.scopeIds, coordinator: self)
                grants.append((waiter, lease))
            } else {
                blockedScopes.formUnion(waiter.scopeIds)
                remaining.append(waiter)
            }
        }

        waiters = remaining
        return grants
    }
}

// MARK: - Lock-Free Batch Decrypt Models

struct MlsBatchDecryptFailure: Equatable {
    let failedIndex: Int
    let errorCode: String?
    let errorMessage: String?
}

struct MlsBatchDecryptResult {
    let messages: [ProcessedMessage]
    let failure: MlsBatchDecryptFailure?
}

// MARK: - 2-Stage Parallel Sync Scheduler

/// Bounded `K = 1...4` concurrent worker pool + dynamic priority scope queue + Stage B single
/// serial committer micro-batcher for Wave 2 high-throughput E2EE offline sync.
///
/// Architecture:
/// - **Stage A (Parallel, `K` workers):** Each worker acquires a per-`scopeCid` lease via
///   `MlsScopeLeaseCoordinator`, runs lock-free `Group.decryptApplicationBatchDeferred(msgs:)` +
///   validation in RAM (never holding the global OpenMLS provider lock), and transfers lease
///   ownership to Stage B without blocking the worker thread.
/// - **Stage B (Single Serial Committer):** Micro-batches Stage A outputs and flushes on
///   `<= 25ms`, `>= 200` messages, priority/foreground scope arrival, contested scope waiter,
///   or wave drain — executing Core Data bulk upsert -> `Provider.saveGroupStatesBatch` WAL
///   `SAVEPOINT` -> durable cursor advance -> lease release in strict Layer 4 durability order.
/// - **Kill-Switch (`maxDecryptWorkers = 1`):** Clamps active Stage A concurrency to `1`,
///   falling back cleanly to strict single-worker serial execution.
final class MlsParallelSyncScheduler {
    static var defaultMaxDecryptWorkers: Int {
        E2eeMlsRolloutControls.defaultMaxDecryptWorkers
    }

    static func clampedWorkerCount(_ requested: Int) -> Int {
        E2eeMlsRolloutControls.clampedMaxDecryptWorkers(requested)
    }

    struct StageBEntry {
        let scopeCid: String
        let lease: MlsScopeLeaseCoordinator.Lease
        let messageCount: Int
        let isPriority: Bool
        let payload: Any
        let onAfterCommit: (() -> Void)?

        init(
            scopeCid: String,
            lease: MlsScopeLeaseCoordinator.Lease,
            messageCount: Int,
            isPriority: Bool,
            payload: Any,
            onAfterCommit: (() -> Void)? = nil
        ) {
            self.scopeCid = scopeCid
            self.lease = lease
            self.messageCount = messageCount
            self.isPriority = isPriority
            self.payload = payload
            self.onAfterCommit = onAfterCommit
        }
    }

    typealias StageAWork = (_ lease: MlsScopeLeaseCoordinator.Lease, _ isPriority: Bool) -> Void
    typealias StageBCommitHandler = (_ batch: [StageBEntry]) -> Void
    typealias SerialCommitDispatcher = (
        _ priority: Operation.QueuePriority,
        _ work: @escaping () -> Void,
        _ onCancel: @escaping () -> Void
    ) -> Void

    private struct QueuedScope {
        let queueKey: String
        let scopeCid: String
        var isPriority: Bool
        var work: StageAWork
    }

    let leaseCoordinator: MlsScopeLeaseCoordinator
    let microBatchMaxDelay: TimeInterval
    let microBatchMaxMessages: Int

    private let stateLock = NSLock()
    private let workerQueue: DispatchQueue
    private let timerQueue: DispatchQueue
    private let fallbackSerialCommitQueue: DispatchQueue
    private let serialCommitDispatcher: SerialCommitDispatcher
    private var stageBCommitHandler: StageBCommitHandler

    private var _maxDecryptWorkers: Int
    private var _activeScopeCid: String?
    private var queuedScopes: [QueuedScope] = []
    private var activeWorkers = 0
    private var inFlightCommitDispatches = 0
    private var pendingCommits: [StageBEntry] = []
    private var bufferedCommitMessageCount = 0
    private var flushTimer: DispatchSourceTimer?
    private var isStopping = false
    private var idleWaiters: [DispatchSemaphore] = []

    // Observability metrics (guarded by stateLock).
    private var _peakConcurrentWorkers = 0
    private var _completedStageABatches = 0
    private var _completedStageBFlushes = 0

    init(
        maxDecryptWorkers: Int = MlsParallelSyncScheduler.defaultMaxDecryptWorkers,
        microBatchMaxDelay: TimeInterval = 0.025,
        microBatchMaxMessages: Int = 400,
        leaseCoordinator: MlsScopeLeaseCoordinator = MlsScopeLeaseCoordinator(),
        serialCommitDispatcher: SerialCommitDispatcher? = nil,
        stageBCommitHandler: @escaping StageBCommitHandler = { _ in }
    ) {
        self._maxDecryptWorkers = Self.clampedWorkerCount(maxDecryptWorkers)
        self.microBatchMaxDelay = max(0.001, microBatchMaxDelay)
        self.microBatchMaxMessages = max(1, microBatchMaxMessages)
        self.leaseCoordinator = leaseCoordinator
        self.workerQueue = DispatchQueue(
            label: "io.ermis.e2e.parallel-decrypt-workers",
            qos: .userInitiated,
            attributes: .concurrent
        )
        self.timerQueue = DispatchQueue(
            label: "io.ermis.e2e.parallel-commit-timer",
            qos: .userInitiated
        )
        let fallbackQueue = DispatchQueue(
            label: "io.ermis.e2e.parallel-serial-committer",
            qos: .userInitiated
        )
        self.fallbackSerialCommitQueue = fallbackQueue
        self.serialCommitDispatcher = serialCommitDispatcher ?? { _, work, _ in
            fallbackQueue.async(execute: work)
        }
        self.stageBCommitHandler = stageBCommitHandler

        leaseCoordinator.onScopeContested = { [weak self] contestedScopes in
            self?.flushPendingCommitsIfHolding(contestedScopes)
        }
        leaseCoordinator.onAnyLeaseReleased = { [weak self] in
            self?.scheduleWorkers()
        }
    }

    var maxDecryptWorkers: Int {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _maxDecryptWorkers
        }
        set {
            let clamped = Self.clampedWorkerCount(newValue)
            stateLock.lock()
            _maxDecryptWorkers = clamped
            stateLock.unlock()
            scheduleWorkers()
        }
    }

    var activeScopeCid: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _activeScopeCid
    }

    var peakConcurrentWorkers: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _peakConcurrentWorkers
    }

    var completedStageABatches: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _completedStageABatches
    }

    var completedStageBFlushes: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _completedStageBFlushes
    }

    func resetMetrics() {
        stateLock.lock()
        _peakConcurrentWorkers = 0
        _completedStageABatches = 0
        _completedStageBFlushes = 0
        stateLock.unlock()
    }

    func installStageBCommitHandler(_ handler: @escaping StageBCommitHandler) {
        stateLock.lock()
        stageBCommitHandler = handler
        stateLock.unlock()
    }

    /// Sets the active foreground scope so it always dequeues ahead of background scopes in
    /// Stage A and immediately flushes any buffered Stage B commit belonging to it.
    func setActiveScope(_ scopeCid: String?) {
        var shouldFlushNow = false
        stateLock.lock()
        _activeScopeCid = scopeCid
        if let scopeCid {
            for idx in queuedScopes.indices where queuedScopes[idx].scopeCid == scopeCid {
                queuedScopes[idx].isPriority = true
            }
            if pendingCommits.contains(where: { $0.scopeCid == scopeCid }) {
                shouldFlushNow = true
            }
        }
        stateLock.unlock()

        if shouldFlushNow {
            flushPendingCommitsNow()
        }
        scheduleWorkers()
    }

    /// Runs `Group.decryptApplicationBatchDeferred(msgs:)` directly on the group without holding
    /// any global OpenMLS `Provider` lock. Preserves healthy prefix `[0..<failedIndex]` on partial error.
    static func decryptApplicationBatchDeferred(
        group: Group,
        ciphertexts: [Data]
    ) throws -> MlsBatchDecryptResult {
        guard !ciphertexts.isEmpty else {
            return MlsBatchDecryptResult(messages: [], failure: nil)
        }
        let output = try group.decryptApplicationBatchDeferred(msgs: ciphertexts)
        let failure: MlsBatchDecryptFailure? = output.failedIndex.map { idx in
            MlsBatchDecryptFailure(
                failedIndex: Int(idx),
                errorCode: output.errorCode,
                errorMessage: output.errorMessage
            )
        }
        return MlsBatchDecryptResult(messages: output.messages, failure: failure)
    }

    /// Enqueues Stage A work for `scopeCid` on the Dynamic Priority Scope Queue.
    /// Duplicate queued entries with the same `queueKey` (defaults to `scopeCid`) are coalesced,
    /// while distinct `queueKey`s sharing an MLS group `scopeCid` (e.g. parent + inherited topic)
    /// both run sequentially under the same per-scope lease without overwriting one another.
    @discardableResult
    func enqueueScope(
        _ scopeCid: String,
        queueKey: String? = nil,
        isPriority: Bool = false,
        stageA: @escaping StageAWork
    ) -> Bool {
        let key = queueKey ?? scopeCid
        stateLock.lock()
        guard !isStopping else {
            stateLock.unlock()
            return false
        }
        let effectivePriority = isPriority || (_activeScopeCid == scopeCid)
        if let existingIdx = queuedScopes.firstIndex(where: { $0.queueKey == key }) {
            if effectivePriority {
                queuedScopes[existingIdx].isPriority = true
            }
            queuedScopes[existingIdx].work = stageA
        } else {
            queuedScopes.append(QueuedScope(
                queueKey: key,
                scopeCid: scopeCid,
                isPriority: effectivePriority,
                work: stageA
            ))
        }
        stateLock.unlock()
        scheduleWorkers()
        return true
    }

    /// Submits a completed Stage A scope payload (along with its held `Lease`) to the Stage B
    /// Single Serial Committer micro-batcher. Does NOT block the calling Stage A worker.
    func submitStageB(_ entry: StageBEntry) {
        var batchToFlush: [StageBEntry]?
        var flushPriority: Operation.QueuePriority = .normal

        stateLock.lock()
        pendingCommits.append(entry)
        bufferedCommitMessageCount += max(0, entry.messageCount)
        let isForeground = entry.isPriority || (_activeScopeCid == entry.scopeCid)
        let shouldFlushImmediately = isStopping
            || isForeground
            || bufferedCommitMessageCount >= microBatchMaxMessages
            || (activeWorkers <= 1 && queuedScopes.isEmpty)

        if shouldFlushImmediately {
            batchToFlush = takePendingCommitsLocked(&flushPriority)
        } else {
            armFlushTimerLocked()
        }
        stateLock.unlock()

        if let batchToFlush {
            dispatchStageBFlush(batchToFlush, priority: flushPriority)
        }
    }

    /// Forces any buffered Stage B micro-batch to flush immediately onto the serial committer.
    func flushPendingCommitsNow() {
        var batchToFlush: [StageBEntry]?
        var flushPriority: Operation.QueuePriority = .normal

        stateLock.lock()
        if !pendingCommits.isEmpty {
            batchToFlush = takePendingCommitsLocked(&flushPriority)
        }
        stateLock.unlock()

        if let batchToFlush {
            dispatchStageBFlush(batchToFlush, priority: flushPriority)
        }
    }

    /// Blocks until all queued Stage A scopes, active workers, and Stage B commits have finished.
    func waitUntilIdle() {
        flushPendingCommitsNow()
        while true {
            stateLock.lock()
            let idle = queuedScopes.isEmpty
                && activeWorkers == 0
                && pendingCommits.isEmpty
                && inFlightCommitDispatches == 0
            if idle {
                stateLock.unlock()
                return
            }
            let sem = DispatchSemaphore(value: 0)
            idleWaiters.append(sem)
            stateLock.unlock()
            sem.wait()
        }
    }

    /// Cancels queued Stage A work, flushes any pending Stage B leases cleanly, cancels waiting
    /// scope leases, and waits until all in-flight Stage A workers and Stage B commits finish.
    func cancelAllAndWait() {
        var batchToFlush: [StageBEntry]?
        var flushPriority: Operation.QueuePriority = .high

        stateLock.lock()
        isStopping = true
        queuedScopes.removeAll()
        cancelFlushTimerLocked()
        if !pendingCommits.isEmpty {
            batchToFlush = takePendingCommitsLocked(&flushPriority)
        }
        stateLock.unlock()

        if let batchToFlush {
            dispatchStageBFlush(batchToFlush, priority: flushPriority)
        }
        leaseCoordinator.cancelPendingWaiters()
        waitUntilIdle()

        stateLock.lock()
        isStopping = false
        stateLock.unlock()
    }

    // MARK: - Internal Scheduling

    private func flushPendingCommitsIfHolding(_ contestedScopes: Set<String>) {
        var batchToFlush: [StageBEntry]?
        var flushPriority: Operation.QueuePriority = .high

        stateLock.lock()
        if !pendingCommits.isEmpty {
            let holdsContested = contestedScopes.isEmpty
                || pendingCommits.contains { contestedScopes.contains($0.scopeCid) }
            if holdsContested {
                batchToFlush = takePendingCommitsLocked(&flushPriority)
                flushPriority = .high
            }
        }
        stateLock.unlock()

        if let batchToFlush {
            dispatchStageBFlush(batchToFlush, priority: flushPriority)
        }
    }

    private func scheduleWorkers() {
        var toDispatch: [(QueuedScope, MlsScopeLeaseCoordinator.Lease, Bool)] = []

        stateLock.lock()
        while !isStopping && activeWorkers < _maxDecryptWorkers && !queuedScopes.isEmpty {
            guard let popped = popNextEligibleScopeLocked() else {
                break
            }
            activeWorkers += 1
            if activeWorkers > _peakConcurrentWorkers {
                _peakConcurrentWorkers = activeWorkers
            }
            toDispatch.append(popped)
        }
        stateLock.unlock()

        for (item, lease, effectivePriority) in toDispatch {
            workerQueue.async { [weak self] in
                defer {
                    self?.workerDidFinish()
                }
                item.work(lease, effectivePriority)
            }
        }
    }

    /// Pops the highest-priority queued scope whose per-scope lease can be acquired right now:
    /// 1. Current foreground `activeScopeCid`
    /// 2. Any explicitly prioritized scope (`isPriority == true`)
    /// 3. First available background scope (FIFO)
    private func popNextEligibleScopeLocked() -> (QueuedScope, MlsScopeLeaseCoordinator.Lease, Bool)? {
        if let activeCid = _activeScopeCid,
           let idx = queuedScopes.firstIndex(where: { $0.scopeCid == activeCid }),
           let lease = leaseCoordinator.tryAcquire(scopeIds: [activeCid]) {
            let item = queuedScopes.remove(at: idx)
            return (item, lease, true)
        }
        for idx in queuedScopes.indices where queuedScopes[idx].isPriority {
            let cid = queuedScopes[idx].scopeCid
            if let lease = leaseCoordinator.tryAcquire(scopeIds: [cid]) {
                let item = queuedScopes.remove(at: idx)
                return (item, lease, true)
            }
        }
        for idx in queuedScopes.indices {
            let cid = queuedScopes[idx].scopeCid
            if let lease = leaseCoordinator.tryAcquire(scopeIds: [cid]) {
                let item = queuedScopes.remove(at: idx)
                return (item, lease, false)
            }
        }
        return nil
    }

    private func workerDidFinish() {
        var batchToFlush: [StageBEntry]?
        var flushPriority: Operation.QueuePriority = .normal

        stateLock.lock()
        activeWorkers = max(0, activeWorkers - 1)
        _completedStageABatches += 1
        // If the wave drained (no active workers and no queued scopes), flush Stage B immediately
        // instead of waiting for the 25ms micro-batch timer.
        if activeWorkers == 0 && queuedScopes.isEmpty && !pendingCommits.isEmpty {
            batchToFlush = takePendingCommitsLocked(&flushPriority)
        }
        let waitersToSignal = signalIdleWaitersIfIdleLocked()
        stateLock.unlock()

        if let batchToFlush {
            dispatchStageBFlush(batchToFlush, priority: flushPriority)
        }
        for sem in waitersToSignal {
            sem.signal()
        }
        scheduleWorkers()
    }

    private func armFlushTimerLocked() {
        guard flushTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        let delayMs = max(1, Int((microBatchMaxDelay * 1000.0).rounded()))
        timer.schedule(deadline: .now() + .milliseconds(delayMs))
        timer.setEventHandler { [weak self] in
            self?.flushPendingCommitsNow()
        }
        flushTimer = timer
        timer.resume()
    }

    private func cancelFlushTimerLocked() {
        flushTimer?.cancel()
        flushTimer = nil
    }

    private func takePendingCommitsLocked(_ priority: inout Operation.QueuePriority) -> [StageBEntry] {
        cancelFlushTimerLocked()
        let batch = pendingCommits
        pendingCommits.removeAll(keepingCapacity: true)
        bufferedCommitMessageCount = 0
        let hasPriority = batch.contains { $0.isPriority || ($0.scopeCid == _activeScopeCid) }
        priority = hasPriority ? .high : .normal
        inFlightCommitDispatches += 1
        return batch
    }

    private func dispatchStageBFlush(_ batch: [StageBEntry], priority: Operation.QueuePriority) {
        guard !batch.isEmpty else {
            stateLock.lock()
            inFlightCommitDispatches = max(0, inFlightCommitDispatches - 1)
            let waitersToSignal = signalIdleWaitersIfIdleLocked()
            stateLock.unlock()
            waitersToSignal.forEach { $0.signal() }
            return
        }

        let finishCommit: (_ invokeAfterCommit: Bool) -> Void = { [weak self] invokeAfterCommit in
            // Always release every scope lease BEFORE invoking post-commit continuations so
            // re-enqueued turns or waiting sends can acquire the scope immediately.
            for entry in batch {
                entry.lease.release()
            }
            if invokeAfterCommit {
                for entry in batch {
                    entry.onAfterCommit?()
                }
            }
            guard let self else { return }
            self.stateLock.lock()
            self.inFlightCommitDispatches = max(0, self.inFlightCommitDispatches - 1)
            if invokeAfterCommit {
                self._completedStageBFlushes += 1
            }
            let waitersToSignal = self.signalIdleWaitersIfIdleLocked()
            self.stateLock.unlock()

            for sem in waitersToSignal {
                sem.signal()
            }
            if invokeAfterCommit {
                self.scheduleWorkers()
            }
        }

        serialCommitDispatcher(priority, { [weak self] in
            guard let self else {
                finishCommit(false)
                return
            }
            self.stateLock.lock()
            let handler = self.stageBCommitHandler
            self.stateLock.unlock()

            defer { finishCommit(true) }
            handler(batch)
        }, {
            finishCommit(false)
        })
    }

    private func signalIdleWaitersIfIdleLocked() -> [DispatchSemaphore] {
        guard queuedScopes.isEmpty,
              activeWorkers == 0,
              pendingCommits.isEmpty,
              inFlightCommitDispatches == 0,
              !idleWaiters.isEmpty else {
            return []
        }
        let waiters = idleWaiters
        idleWaiters.removeAll()
        return waiters
    }
}
