//
// Copyright 2025 Ermis Inc.
//

import Foundation

enum MlsMutationExecutorError: Error {
    case operationCancelled
}

/// The only runtime executor allowed to mutate OpenMLS group state.
///
/// OpenMLS groups share one SQLite provider. Until provider-level concurrent mutation is proven
/// safe, the executor deliberately uses one worker globally. Per-scope dependencies additionally
/// preserve enqueue order when a high-priority realtime/send operation is queued behind an older
/// low-priority sync operation for the same MLS group.
final class MlsMutationExecutor {
    /// Asynchronous non-blocking gate that acquires a per-scope lease from
    /// `MlsScopeLeaseCoordinator` on `leaseGateQueue` BEFORE the dependent
    /// `MutationOperation` becomes ready to occupy `MlsMutationExecutor`'s serial queue.
    private final class LeaseGateOperation: Operation, @unchecked Sendable {
        private let scopeIds: Set<String>
        private let leasePriority: Operation.QueuePriority
        private weak var coordinator: MlsScopeLeaseCoordinator?
        private let stateLock = NSLock()
        private var _executing = false
        private var _finished = false
        private var waiterId: UUID?
        private var grantedLease: MlsScopeLeaseCoordinator.Lease?

        init(
            scopeIds: Set<String>,
            priority: Operation.QueuePriority,
            coordinator: MlsScopeLeaseCoordinator
        ) {
            self.scopeIds = scopeIds
            self.leasePriority = priority
            self.coordinator = coordinator
            super.init()
            self.queuePriority = priority
        }

        override var isAsynchronous: Bool { true }
        override var isExecuting: Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _executing
        }
        override var isFinished: Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _finished
        }

        override func start() {
            stateLock.lock()
            if isCancelled {
                let leaseToRelease = grantedLease
                grantedLease = nil
                stateLock.unlock()
                leaseToRelease?.release()
                transitionToFinished()
                return
            }
            guard let coordinator else {
                stateLock.unlock()
                transitionToFinished()
                return
            }
            stateLock.unlock()

            willChangeValue(forKey: "isExecuting")
            stateLock.lock()
            _executing = true
            stateLock.unlock()
            didChangeValue(forKey: "isExecuting")

            let token = coordinator.acquireAsync(
                scopeIds: scopeIds,
                priority: leasePriority,
                onGranted: { [weak self] lease in
                    guard let self else {
                        lease.release()
                        return
                    }
                    self.stateLock.lock()
                    let cancelledNow = self.isCancelled
                    if !cancelledNow {
                        self.grantedLease = lease
                    }
                    self.waiterId = nil
                    self.stateLock.unlock()
                    if cancelledNow {
                        lease.release()
                    }
                    self.transitionToFinished()
                },
                onCancelled: { [weak self] in
                    guard let self else { return }
                    self.stateLock.lock()
                    self.waiterId = nil
                    self.stateLock.unlock()
                    self.transitionToFinished()
                }
            )

            stateLock.lock()
            if !_finished {
                waiterId = token
            }
            let shouldCancelNow = isCancelled && waiterId != nil
            let tokenToCancel = shouldCancelNow ? waiterId : nil
            if shouldCancelNow {
                waiterId = nil
            }
            stateLock.unlock()

            if let tokenToCancel {
                coordinator.cancelWaiter(id: tokenToCancel)
            }
        }

        override func cancel() {
            super.cancel()
            stateLock.lock()
            let token = waiterId
            waiterId = nil
            let leaseToRelease = grantedLease
            grantedLease = nil
            let owner = coordinator
            stateLock.unlock()

            if let token {
                owner?.cancelWaiter(id: token)
            }
            leaseToRelease?.release()
        }

        func releaseLease() {
            stateLock.lock()
            let leaseToRelease = grantedLease
            grantedLease = nil
            stateLock.unlock()
            leaseToRelease?.release()
        }

        deinit {
            releaseLease()
        }

        private func transitionToFinished() {
            stateLock.lock()
            guard !_finished else {
                stateLock.unlock()
                return
            }
            let wasExecuting = _executing
            stateLock.unlock()

            if wasExecuting {
                willChangeValue(forKey: "isExecuting")
            }
            willChangeValue(forKey: "isFinished")
            stateLock.lock()
            _executing = false
            _finished = true
            stateLock.unlock()
            if wasExecuting {
                didChangeValue(forKey: "isExecuting")
            }
            didChangeValue(forKey: "isFinished")
        }
    }

    private final class MutationOperation: Operation, @unchecked Sendable {
        weak var owner: MlsMutationExecutor?
        let work: () -> Void
        let onCancel: (() -> Void)?
        let leaseGate: LeaseGateOperation?

        init(
            owner: MlsMutationExecutor,
            leaseGate: LeaseGateOperation? = nil,
            work: @escaping () -> Void,
            onCancel: (() -> Void)? = nil
        ) {
            self.owner = owner
            self.leaseGate = leaseGate
            self.work = work
            self.onCancel = onCancel
            super.init()
            if let leaseGate {
                addDependency(leaseGate)
            }
        }

        override func main() {
            defer { leaseGate?.releaseLease() }
            guard !isCancelled, let owner else {
                onCancel?()
                return
            }
            owner.withExecutionScope(work)
        }

        override func cancel() {
            super.cancel()
            leaseGate?.cancel()
            leaseGate?.releaseLease()
        }
    }

    private let queue: OperationQueue
    private let leaseGateQueue: OperationQueue
    private let stateLock = NSLock()
    private var lastOperationByScope: [String: Operation] = [:]
    private var isStopping = false
    private let executionKey: String

    /// Shared per-scope lease coordinator (wired by `E2eRepository` to `MlsParallelSyncScheduler`).
    /// When `nil`, preserves legacy single-queue dependency chaining.
    var scopeLeaseCoordinator: MlsScopeLeaseCoordinator?

    init(label: String = "io.ermis.e2e.mls-mutation") {
        executionKey = "\(label).\(UUID().uuidString)"
        queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = label
        leaseGateQueue = OperationQueue()
        leaseGateQueue.maxConcurrentOperationCount = OperationQueue.defaultMaxConcurrentOperationCount
        leaseGateQueue.name = "\(label).lease-gate"
    }

    var isExecuting: Bool {
        Thread.current.threadDictionary[executionKey] as? Bool == true
    }

    @discardableResult
    func enqueue(
        scopeIds: Set<String>,
        priority: Operation.QueuePriority = .normal,
        work: @escaping () -> Void
    ) -> Operation {
        let requestId = UUID().uuidString.lowercased(), started = ProcessInfo.processInfo.systemUptime
        let count = scopeIds.count
        func trace(_ stage: String) {
            let elapsed = max(0, Int((ProcessInfo.processInfo.systemUptime - started) * 1000))
            log.info("session_native request_id=\(requestId) stage=\(stage) scopes=\(count) elapsed_ms=\(elapsed)", subsystems: .mls)
        }
        trace("queued")

        stateLock.lock()
        let coordinator = scopeLeaseCoordinator
        let gate = coordinator.map { LeaseGateOperation(scopeIds: scopeIds, priority: priority, coordinator: $0) }
        let operation = MutationOperation(owner: self, leaseGate: gate) {
            trace("started"); defer { trace("finished") }; work()
        }
        operation.queuePriority = priority

        if isStopping {
            gate?.cancel()
            operation.cancel()
        } else if coordinator == nil {
            for scopeId in scopeIds {
                if let previous = lastOperationByScope[scopeId], !previous.isFinished {
                    operation.addDependency(previous)
                }
                lastOperationByScope[scopeId] = operation
            }
        }
        if let gate {
            leaseGateQueue.addOperation(gate)
        }
        queue.addOperation(operation)
        stateLock.unlock()
        return operation
    }

    /// Enqueues serial work whose caller ALREADY holds the required `MlsScopeLeaseCoordinator.Lease`(s)
    /// (used by Stage B micro-batch commits and pre-leased handoffs from Stage A to avoid deadlocking
    /// by re-acquiring a held scope lease).
    @discardableResult
    func enqueuePreLeased(
        priority: Operation.QueuePriority = .normal,
        work: @escaping () -> Void,
        onCancel: (() -> Void)? = nil
    ) -> Operation {
        stateLock.lock()
        let operation = MutationOperation(owner: self, leaseGate: nil, work: work, onCancel: onCancel)
        operation.queuePriority = priority
        if isStopping {
            operation.cancel()
        }
        queue.addOperation(operation)
        stateLock.unlock()
        return operation
    }

    func sync<T>(
        scopeIds: Set<String>,
        priority: Operation.QueuePriority = .normal,
        work: @escaping () throws -> T
    ) throws -> T {
        if isExecuting {
            return try work()
        }

        if let coordinator = scopeLeaseCoordinator {
            let lease = try coordinator.acquireBlocking(scopeIds: scopeIds, priority: priority)
            defer { lease.release() }
            var result: Result<T, Error>?
            let operation = enqueuePreLeased(priority: priority) {
                result = Result { try work() }
            }
            operation.waitUntilFinished()
            guard let result else {
                throw MlsMutationExecutorError.operationCancelled
            }
            return try result.get()
        }

        var result: Result<T, Error>?
        let operation = enqueue(scopeIds: scopeIds, priority: priority) {
            result = Result { try work() }
        }
        operation.waitUntilFinished()
        guard let result else {
            throw MlsMutationExecutorError.operationCancelled
        }
        return try result.get()
    }

    func assertIsExecuting(file: StaticString = #fileID, line: UInt = #line) {
        assert(
            isExecuting,
            "OpenMLS group mutation occurred outside MlsMutationExecutor",
            file: file,
            line: line
        )
    }

    func cancelAllAndWait() {
        assert(!isExecuting, "Cannot synchronously stop MlsMutationExecutor from its own worker")
        stateLock.lock()
        isStopping = true
        let coordinator = scopeLeaseCoordinator
        leaseGateQueue.cancelAllOperations()
        queue.cancelAllOperations()
        stateLock.unlock()
        coordinator?.cancelPendingWaiters()
        leaseGateQueue.waitUntilAllOperationsAreFinished()
        queue.waitUntilAllOperationsAreFinished()
        stateLock.lock()
        lastOperationByScope.removeAll()
        isStopping = false
        stateLock.unlock()
    }

    private func withExecutionScope(_ work: () -> Void) {
        let dictionary = Thread.current.threadDictionary
        let previous = dictionary[executionKey]
        dictionary[executionKey] = true
        defer {
            if let previous {
                dictionary[executionKey] = previous
            } else {
                dictionary.removeObject(forKey: executionKey)
            }
        }
        work()
    }
}
