//
// Copyright 2025 Ermis Inc.
//

import Foundation
import ErmisShared


/// This class is in charge of the synchronization of our local storage with the remote.
/// When executing a sync, it will remove outdated elements, and will refresh the content to always show the latest data.
class SyncRepository {
    private let config: ErmisClientConfig
    private let database: DatabaseContainer
    private let apiClient: APIClient

    private let syncStickerQueue = DispatchQueue(label: "network.ermis.sync-sticker-queue", qos: .unspecified)

    // Operation queue for fetching sticker packs.
    private lazy var fetchStickerPacksOperationQueue = {
        let operationQueue = OperationQueue()
        operationQueue.maxConcurrentOperationCount = 1
        operationQueue.qualityOfService = .default
        operationQueue.name = "network.ermis.fetch-sticker-pack"
        operationQueue.underlyingQueue = self.syncStickerQueue
        return operationQueue
    }()

    // Operation queue for fetching sticker pack.
    private lazy var fetchStickerPackDetailOperationQueue: OperationQueue = {
        let operationQueue = OperationQueue()
        operationQueue.maxConcurrentOperationCount = 5
        operationQueue.qualityOfService = .default
        operationQueue.name = "network.ermis.fetch-sticker"
        return operationQueue
    }()

    private var stickerPackList: StickerPackListPayload?
    // A boolean value that determines whether the sticker sync operation is in progress.
    // `true` if the sync operation is inprogress.
    private var isSyncingSticker: Bool = false
    // A boolean value that indicates whether the sticker has fully synced.
    // `true` if the sticker is fully synced
    private var hasSyncSticker: Bool = false

    let offlineRequestsRepository: OfflineRequestsRepository
    /// Shared client-wide unified sync scheduler (`B07`). Global, channel, and E2EE sync lanes
    /// keep strictly separate cursors while sharing bounded concurrency and 429 backoff budget.
    var unifiedSyncScheduler: UnifiedSyncScheduler?

    var unifiedSyncSchedulerEnabled: Bool {
        config.unifiedSyncSchedulerEnabled
    }

    init(
        config: ErmisClientConfig,
        offlineRequestsRepository: OfflineRequestsRepository,
        database: DatabaseContainer,
        apiClient: APIClient,
        unifiedSyncScheduler: UnifiedSyncScheduler? = nil
    ) {
        self.config = config
        self.offlineRequestsRepository = offlineRequestsRepository
        self.database = database
        self.apiClient = apiClient
        self.unifiedSyncScheduler = unifiedSyncScheduler
    }

    deinit {
        apiClient.exitRecoveryMode()
    }

    func subscribe() {
        apiClient.sseRequest(endpoint: .subscribe(), completion: { [weak self] ssePayload, error in
            if let ssePayload, let userPayload = ssePayload.user {
                self?.database.write { session in
                    try? session.saveUser(payload: userPayload, projectId: userPayload.projectId)
                }
            }
        })
    }

    package func syncStickersIfNeeded() {
        guard !hasSyncSticker, !isSyncingSticker else {
            return
        }
        isSyncingSticker = true
        syncStickerQueue.sync {
            syncStickers()
        }
    }

    /// Coordinates a global sync task through `UnifiedSyncScheduler` (keeping the global cursor
    /// lane strictly isolated from `channel_sync` and `e2ee_scope_sync`). Bypasses the scheduler
    /// cleanly when `config.unifiedSyncSchedulerEnabled == false`.
    func coordinateGlobalSync(
        scopes: [String] = [],
        cursorKey: String = "",
        trigger: SyncTelemetryTrigger = .manualRefresh,
        execute: @escaping UnifiedSyncScheduler.Executor
    ) async throws -> SyncJobOutcome {
        guard unifiedSyncSchedulerEnabled, let scheduler = unifiedSyncScheduler else {
            let ctx = SyncExecutionContext(
                syncKind: .globalSync,
                trigger: trigger,
                priority: UnifiedSyncScheduler.priority(for: trigger, isForeground: false),
                scopes: scopes.sorted(),
                cursorKey: cursorKey,
                scopeCursors: [:],
                sessionEpoch: 0,
                attempt: 0,
                pageIndex: 0,
                queueWaitMs: 0,
                coalescedCount: 0,
                isFollowUp: false
            )
            let result = try await execute(ctx)
            return SyncJobOutcome(
                syncKind: .globalSync,
                trigger: trigger,
                scopesExecuted: ctx.scopes,
                returnedEvents: result.returnedEvents,
                httpStatus: result.httpStatus,
                queueWaitMs: 0,
                coalescedCount: 0,
                retryCount: 0,
                pagesExecuted: 1,
                wasCoalesced: false,
                sessionEpoch: 0,
                payload: result.payload
            )
        }
        let request = SyncJobRequest(
            syncKind: .globalSync,
            trigger: trigger,
            scopes: scopes,
            cursorKey: cursorKey,
            batchable: false,
            isForeground: false
        )
        return try await scheduler.schedule(request, execute: execute)
    }

    /// Coordinates a per-channel sync task (`channel_sync` lane, isolated channel `msg_seq` cursor)
    /// through `UnifiedSyncScheduler`. Bypasses cleanly when `config.unifiedSyncSchedulerEnabled == false`.
    func coordinateChannelSync(
        cid: ChannelId,
        cursorKey: String = "",
        trigger: SyncTelemetryTrigger = .channelGap,
        isForeground: Bool = false,
        execute: @escaping UnifiedSyncScheduler.Executor
    ) async throws -> SyncJobOutcome {
        guard unifiedSyncSchedulerEnabled, let scheduler = unifiedSyncScheduler else {
            let ctx = SyncExecutionContext(
                syncKind: .channelSync,
                trigger: trigger,
                priority: UnifiedSyncScheduler.priority(for: trigger, isForeground: isForeground),
                scopes: [cid.rawValue],
                cursorKey: cursorKey,
                scopeCursors: [:],
                sessionEpoch: 0,
                attempt: 0,
                pageIndex: 0,
                queueWaitMs: 0,
                coalescedCount: 0,
                isFollowUp: false
            )
            let result = try await execute(ctx)
            return SyncJobOutcome(
                syncKind: .channelSync,
                trigger: trigger,
                scopesExecuted: ctx.scopes,
                returnedEvents: result.returnedEvents,
                httpStatus: result.httpStatus,
                queueWaitMs: 0,
                coalescedCount: 0,
                retryCount: 0,
                pagesExecuted: 1,
                wasCoalesced: false,
                sessionEpoch: 0,
                payload: result.payload
            )
        }
        let request = SyncJobRequest(
            syncKind: .channelSync,
            trigger: trigger,
            scopes: [cid.rawValue],
            cursorKey: cursorKey,
            batchable: false,
            isForeground: isForeground
        )
        return try await scheduler.schedule(request, execute: execute)
    }

    /// Sync with lastest version of all sticker packs.
    func syncStickers(completion: (() -> Void)? = nil) {
        if unifiedSyncSchedulerEnabled, let scheduler = unifiedSyncScheduler {
            let request = SyncJobRequest(
                syncKind: .globalSync,
                trigger: .periodicPoll,
                priority: .p4Maintenance,
                scopes: ["__stickers__"],
                cursorKey: "stickers",
                batchable: false,
                isForeground: false
            )
            Task { [weak self] in
                guard let self else {
                    completion?()
                    return
                }
                do {
                    _ = try await scheduler.schedule(request) { _ in
                        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<SyncExecutionResult, Error>) in
                            self.performSyncStickersRequest {
                                cont.resume(returning: SyncExecutionResult(returnedEvents: 0, httpStatus: 200))
                            }
                        }
                    }
                    completion?()
                } catch {
                    self.isSyncingSticker = false
                    completion?()
                }
            }
            return
        }
        performSyncStickersRequest(completion: completion)
    }

    private func performSyncStickersRequest(completion: (() -> Void)? = nil) {
        let finishLock = NSLock()
        var didFinish = false
        let finishOnce: () -> Void = {
            finishLock.lock()
            guard !didFinish else {
                finishLock.unlock()
                return
            }
            didFinish = true
            finishLock.unlock()
            completion?()
        }
        apiClient.request(endpoint: .stickerPacks()) { [weak self] result in
            guard let self else {
                finishOnce()
                return
            }
            switch result {
            case .success(let stickerPackListPayload):
                self.stickerPackList = stickerPackListPayload

                self.database.write({ [weak self] session in
                    guard let self else {
                        finishOnce()
                        return
                    }
                    do {
                        var stickerPacks = try session.getStickerPacks()
                        // Add recents pack if needed
                        if !stickerPacks.contains(where: { $0.id == StickerPack.recentsPackId}) {
                            let recentStickerPack = StickerPackPayload(id: StickerPack.recentsPackId, title: "Recents", stickers: [])
                            session.saveStickerPacks(payload: recentStickerPack, at: -1)
                        }

                        stickerPacks.removeAll(where: { $0.id == StickerPack.recentsPackId})
                        // Compare the new set with the old set to identify differences,
                        // then update using the new set.
                        let oldPackSet = Set(stickerPacks.map({ $0.id}))
                        let newPackSet = Set(stickerPackListPayload.packs)

                        let packsNeedToRemove = oldPackSet.subtracting(newPackSet)
                        var packsNeedToAdd = newPackSet.subtracting(oldPackSet)
                        let commonPacks = oldPackSet.intersection(newPackSet)
                        
                        if !packsNeedToRemove.isEmpty {
                            let removedPackDTOList = stickerPacks.filter({ pack in
                                return packsNeedToRemove.contains(pack.id)
                            })

                            for removedPackDTO in removedPackDTOList {
                                session.deleteStickerPack(removedPackDTO)
                            }
                        }

                        if !commonPacks.isEmpty {
                            let commonPackDTOList = stickerPacks.filter({ pack in
                                return commonPacks.contains(pack.id)
                            })
                            for commonPackDTO in commonPackDTOList {
                                if let index = stickerPackListPayload.packs.firstIndex(of: commonPackDTO.id), commonPackDTO.orderIndex != index {
                                    commonPackDTO.orderIndex = Int64(index)
                                }
                                if !commonPackDTO.stickers.compactMap{ $0 as? StickerDTO }.allSatisfy({ $0.data != nil}) {
                                    packsNeedToAdd.insert(commonPackDTO.id)
                                }
                            }
                        }                                                                                                                                             
                        var dispatchedPackFetch = false
                        // Fetch pack that is missing, or not get full data of sticker.
                        if !packsNeedToAdd.isEmpty {
                            dispatchedPackFetch = true
                            self.fetchStickerPacks(packsNeedToAdd, completion: { [weak self] in
                                self?.isSyncingSticker = false
                                finishOnce()
                            })
                        } else {
                            self.hasSyncSticker = true
                            self.isSyncingSticker = false
                        }
                        if !dispatchedPackFetch {
                            finishOnce()
                        }
                    }
                    catch (let error) {
                        log.warning("[Database] Failed to get sticker packes with error: \(error)")
                        self.isSyncingSticker = false
                        finishOnce()
                    }
                }, completion: { error in
                    if let error {
                        log.error("[Sync] sync stickers finished with error:\(error)")
                        finishOnce()
                    }
                })
            case .failure(let error):
                log.warning("[Sync] Failed to sync stickers with error: \(error)")
                self.isSyncingSticker = false
                finishOnce()
            }
        }
    }

    /// Fetch all sticker packs by their IDs
    /// - Parameters:
    ///  - packs: The list of pack id.
    ///  - completion: The completion closure.
    func fetchStickerPacks(_ packs: Set<String>, completion: (() -> Void)?) {
        var loadedPacks: Array<StickerPackPayload> = []

        let operations = packs.map({ pack in
            let index = stickerPackList?.packs.firstIndex(of: pack) ?? 0
            return GetStickerPackOperation(packName: pack,
                                           packIndex: index,
                                           apiClient: apiClient,
                                           database: database,
                                           queue: fetchStickerPackDetailOperationQueue) { result in
                switch result {
                case .success(let stickerPayload):
                    log.debug("[Sync] Got sticker pack: \(pack)")
                    loadedPacks.append(stickerPayload)
                case .failure(let error):
                    log.debug("[Sync] Failed to get sticker pack: \(pack) with error: \(error)")
                }
            }
        })

        let completeOperation = BlockOperation {
            self.database.write ({ [weak self] session in
                for packPayload in loadedPacks {
                    let index = self?.stickerPackList?.packs.firstIndex(of: packPayload.id) ?? 0
                    session.saveStickerPacks(payload: packPayload, at: index)
                }
            }, completion: { [weak self] error in
                if loadedPacks.count == packs.count,
                   loadedPacks.allSatisfy { pack in
                    return pack.stickers.allSatisfy({ $0.data != nil })
                },
                error == nil {
                    // Mark hasSyncSticker when all packs are synced to skip re-sync."
                    self?.hasSyncSticker = true
                }
                completion?()
            })
        }

        for operation in operations {
            completeOperation.addDependency(operation)
        }

        fetchStickerPacksOperationQueue.addOperations(operations, waitUntilFinished: false)
        fetchStickerPacksOperationQueue.addOperation(completeOperation)
    }

    func queueOfflineRequest(endpoint: DataEndpoint) {
        guard config.isLocalStorageEnabled else { return }
        offlineRequestsRepository.queueOfflineRequest(endpoint: endpoint)
    }
}
