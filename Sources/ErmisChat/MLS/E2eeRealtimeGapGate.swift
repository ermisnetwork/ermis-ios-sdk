import Foundation

/// Layer 1 Defense (iOS): Contiguous `msg_seq` Gap Gate + 250ms Reorder Hold + `scope_sync` Escalation.
///
/// Mirrors Web (`RealtimeMsgSeqGapGate`) and Android (`MlsRealtimeGapGate`) with identical constants:
/// - `smallGapMax = 5`
/// - `reorderHoldInterval = 0.25` (250ms, within 200-300ms spec)
///
/// Invariant: never invoke OpenMLS `process_message()` on a live WS message whose
/// `msg_seq > lastContiguousSeq + 1` while an earlier message is unprocessed.
final class E2eeRealtimeGapGate<Item> {
    enum Decision: Equatable {
        case processNow
        case holdReorder
        case escalateSync
        case deferLocked
    }

    static var defaultSmallGapMax: UInt64 { 5 }
    static var defaultReorderHoldInterval: TimeInterval { 0.25 }
    static var defaultMaxHoldItemsPerCid: Int { 32 }

    typealias TimerScheduler = (TimeInterval, @escaping () -> Void) -> () -> Void
    typealias GapEscalationHandler = (_ scopeCid: String, _ routeCid: String, _ reason: String) -> Void

    private final class HoldBucket {
        let scopeCid: String
        var pendingBySeq: [UInt64: Item] = [:]
        var knownSeqs: Set<UInt64> = []
        var cancelTimer: (() -> Void)?

        init(scopeCid: String) {
            self.scopeCid = scopeCid
        }
    }

    private let smallGapMax: UInt64
    private let reorderHoldInterval: TimeInterval
    private let maxHoldItemsPerCid: Int
    private let scheduleTimeout: TimerScheduler
    private let onGapEscalated: GapEscalationHandler

    private let lock = NSLock()
    private var lastContiguousByCid: [String: UInt64] = [:]
    private var observedCidsByScope: [String: Set<String>] = [:]
    private var gapLockedScopes: Set<String> = []
    private var holdByCid: [String: HoldBucket] = [:]
    private var closed = false

    private(set) var microReorderHits: Int = 0
    private(set) var reorderTimeouts: Int = 0
    private(set) var largeGapEscalations: Int = 0

    init(
        smallGapMax: UInt64 = E2eeRealtimeGapGate.defaultSmallGapMax,
        reorderHoldInterval: TimeInterval = E2eeRealtimeGapGate.defaultReorderHoldInterval,
        maxHoldItemsPerCid: Int = E2eeRealtimeGapGate.defaultMaxHoldItemsPerCid,
        timerQueue: DispatchQueue = DispatchQueue(label: "io.ermis.e2e.realtime-gap-gate"),
        scheduleTimeout: TimerScheduler? = nil,
        onGapEscalated: @escaping GapEscalationHandler = { _, _, _ in }
    ) {
        self.smallGapMax = smallGapMax
        self.reorderHoldInterval = reorderHoldInterval
        self.maxHoldItemsPerCid = maxHoldItemsPerCid
        self.scheduleTimeout = scheduleTimeout ?? { interval, block in
            let work = DispatchWorkItem(block: block)
            timerQueue.asyncAfter(deadline: .now() + interval, execute: work)
            return { work.cancel() }
        }
        self.onGapEscalated = onGapEscalated
    }

    func lastContiguousSeq(for routeCid: String) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return lastContiguousByCid[routeCid]
    }

    func isScopeGapLocked(_ scopeCid: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gapLockedScopes.contains(scopeCid)
    }

    func holdCount(for routeCid: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return holdByCid[routeCid]?.pendingBySeq.count ?? 0
    }

    func evaluateIncoming(
        routeCid: String,
        scopeCid: String,
        seq: UInt64?,
        item: Item?
    ) -> Decision {
        var escalatedReason: String?
        let decision: Decision = {
            lock.lock()
            defer { lock.unlock() }
            if closed || gapLockedScopes.contains(scopeCid) {
                return .deferLocked
            }
            guard let seq, seq > 0 else { return .processNow }
            guard let last = lastContiguousByCid[routeCid] else { return .processNow }
            if seq <= last { return .processNow }
            let gap = seq - last
            if gap == 1 { return .processNow }
            if gap <= smallGapMax {
                let bucket: HoldBucket
                if let existing = holdByCid[routeCid] {
                    bucket = existing
                } else {
                    bucket = HoldBucket(scopeCid: scopeCid)
                    holdByCid[routeCid] = bucket
                }
                if bucket.pendingBySeq.count >= maxHoldItemsPerCid && bucket.pendingBySeq[seq] == nil {
                    escalatedReason = "large_gap"
                    lockAndClearScopeLocked(scopeCid)
                    largeGapEscalations += 1
                    return .escalateSync
                }
                if let item {
                    bucket.pendingBySeq[seq] = item
                }
                if bucket.cancelTimer == nil {
                    bucket.cancelTimer = scheduleTimeout(reorderHoldInterval) { [weak self] in
                        self?.onHoldTimerExpired(routeCid: routeCid)
                    }
                }
                return .holdReorder
            }
            escalatedReason = "large_gap"
            lockAndClearScopeLocked(scopeCid)
            largeGapEscalations += 1
            return .escalateSync
        }()
        if let reason = escalatedReason {
            onGapEscalated(scopeCid, routeCid, reason)
        }
        return decision
    }

    /// Observes an authoritative server `msg_seq` for an already-known or non-encrypted message
    /// (e.g. join/leave system notices, own accepted sends, cached WS echoes) WITHOUT skipping
    /// over missing intermediate messages and WITHOUT dropping the seq when an earlier encrypted
    /// message is still in flight.
    @discardableResult
    func observeKnownSeq(
        routeCid: String,
        scopeCid: String,
        seq: UInt64?
    ) -> [Item] {
        guard let seq, seq > 0 else { return [] }
        var escalatedReason: String?
        var shouldDelegateContiguous = false
        lock.lock()
        observedCidsByScope[scopeCid, default: []].insert(routeCid)
        if closed || gapLockedScopes.contains(scopeCid) {
            lock.unlock()
            return []
        }
        if let last = lastContiguousByCid[routeCid] {
            if seq <= last &+ 1 {
                shouldDelegateContiguous = true
            } else {
                let gap = seq - last
                if gap <= smallGapMax {
                    let bucket: HoldBucket
                    if let existing = holdByCid[routeCid] {
                        bucket = existing
                    } else {
                        bucket = HoldBucket(scopeCid: scopeCid)
                        holdByCid[routeCid] = bucket
                    }
                    bucket.knownSeqs.insert(seq)
                    if bucket.cancelTimer == nil {
                        bucket.cancelTimer = scheduleTimeout(reorderHoldInterval) { [weak self] in
                            self?.onHoldTimerExpired(routeCid: routeCid)
                        }
                    }
                } else {
                    escalatedReason = "large_gap"
                    lockAndClearScopeLocked(scopeCid)
                    largeGapEscalations += 1
                }
            }
        } else {
            shouldDelegateContiguous = true
        }
        lock.unlock()
        if shouldDelegateContiguous {
            return recordContiguousSeq(routeCid: routeCid, scopeCid: scopeCid, seq: seq)
        }
        if let reason = escalatedReason {
            onGapEscalated(scopeCid, routeCid, reason)
        }
        return []
    }

    /// Records a durably decrypted/verified contiguous sequence and returns any previously held
    /// items that now form an immediately contiguous run `[seq + 1, seq + 2, ...]` so the caller
    /// can drain them sequentially with zero HTTP `/sync`.
    @discardableResult
    func recordContiguousSeq(
        routeCid: String,
        scopeCid: String,
        seq: UInt64?
    ) -> [Item] {
        guard let seq, seq > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        observedCidsByScope[scopeCid, default: []].insert(routeCid)
        if let prev = lastContiguousByCid[routeCid] {
            if seq > prev {
                lastContiguousByCid[routeCid] = seq
            }
        } else {
            lastContiguousByCid[routeCid] = seq
        }
        guard let bucket = holdByCid[routeCid] else { return [] }
        var current = lastContiguousByCid[routeCid] ?? seq
        for heldSeq in Array(bucket.pendingBySeq.keys) where heldSeq <= current {
            bucket.pendingBySeq.removeValue(forKey: heldSeq)
        }
        bucket.knownSeqs = bucket.knownSeqs.filter { $0 > current }
        var drained: [Item] = []
        var progressed = false
        while true {
            let nextExpected = current &+ 1
            if let readyItem = bucket.pendingBySeq.removeValue(forKey: nextExpected) {
                bucket.knownSeqs.remove(nextExpected)
                drained.append(readyItem)
                current = nextExpected
                progressed = true
            } else if drained.isEmpty, bucket.knownSeqs.remove(nextExpected) != nil {
                current = nextExpected
                lastContiguousByCid[routeCid] = current
                progressed = true
            } else {
                break
            }
        }
        if !drained.isEmpty {
            microReorderHits += 1
        }
        if bucket.pendingBySeq.isEmpty && bucket.knownSeqs.isEmpty {
            bucket.cancelTimer?()
            bucket.cancelTimer = nil
            holdByCid.removeValue(forKey: routeCid)
        } else if progressed {
            bucket.cancelTimer?()
            bucket.cancelTimer = scheduleTimeout(reorderHoldInterval) { [weak self] in
                self?.onHoldTimerExpired(routeCid: routeCid)
            }
        }
        return drained
    }

    func lockScope(_ scopeCid: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        lockAndClearScopeLocked(scopeCid)
    }

    func unlockScope(_ scopeCid: String) {
        lock.lock()
        defer { lock.unlock() }
        gapLockedScopes.remove(scopeCid)
        clearHoldForScopeLocked(scopeCid)
    }

    func clearScope(_ scopeCid: String) {
        lock.lock()
        defer { lock.unlock() }
        gapLockedScopes.remove(scopeCid)
        clearHoldForScopeLocked(scopeCid)
        if let cids = observedCidsByScope.removeValue(forKey: scopeCid) {
            for cid in cids {
                lastContiguousByCid.removeValue(forKey: cid)
            }
        }
        lastContiguousByCid.removeValue(forKey: scopeCid)
    }

    func clearRoute(_ routeCid: String) {
        lock.lock()
        defer { lock.unlock() }
        lastContiguousByCid.removeValue(forKey: routeCid)
        if let bucket = holdByCid.removeValue(forKey: routeCid) {
            bucket.cancelTimer?()
            bucket.cancelTimer = nil
        }
    }

    func reset(closeGate: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        if closeGate {
            closed = true
        }
        for bucket in holdByCid.values {
            bucket.cancelTimer?()
            bucket.cancelTimer = nil
        }
        holdByCid.removeAll()
        gapLockedScopes.removeAll()
        lastContiguousByCid.removeAll()
        observedCidsByScope.removeAll()
    }

    private func onHoldTimerExpired(routeCid: String) {
        var escalatedScope: String?
        lock.lock()
        if !closed, let bucket = holdByCid[routeCid] {
            bucket.cancelTimer = nil
            if bucket.pendingBySeq.isEmpty && bucket.knownSeqs.isEmpty {
                holdByCid.removeValue(forKey: routeCid)
            } else {
                reorderTimeouts += 1
                escalatedScope = bucket.scopeCid
                lockAndClearScopeLocked(bucket.scopeCid)
            }
        }
        lock.unlock()
        if let scope = escalatedScope {
            onGapEscalated(scope, routeCid, "reorder_timeout")
        }
    }

    private func lockAndClearScopeLocked(_ scopeCid: String) {
        gapLockedScopes.insert(scopeCid)
        clearHoldForScopeLocked(scopeCid)
    }

    private func clearHoldForScopeLocked(_ scopeCid: String) {
        let matchingCids = holdByCid.compactMap { cid, bucket in
            bucket.scopeCid == scopeCid ? cid : nil
        }
        for cid in matchingCids {
            if let bucket = holdByCid.removeValue(forKey: cid) {
                bucket.cancelTimer?()
                bucket.cancelTimer = nil
            }
        }
    }
}
