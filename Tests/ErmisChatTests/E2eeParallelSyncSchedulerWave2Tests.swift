//
// Copyright 2026 Ermis Inc.
//

import CoreData
import CryptoKit
import Foundation
import SQLite3
import XCTest
import open_mls_ios
@testable import ErmisChat

final class E2eeParallelSyncSchedulerWave2Tests: XCTestCase {
    private final class InMemoryDeviceSecureStore: MlsDeviceIdSecureStoring {
        var values: [String: String] = [:]
        func load(userId: String) throws -> String? { values[userId] }
        func save(deviceId: String, userId: String) throws { values[userId] = deviceId }
        func remove(userId: String) throws { values.removeValue(forKey: userId) }
    }

    private func makeClient(userId: String, root: URL, suitePrefix: String = "Wave2") throws -> MlsClient {
        let suiteName = "\(suitePrefix).\(userId).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let client = MlsClient(
            storageFolderURL: root.appendingPathComponent(userId, isDirectory: true),
            deviceIdStore: MlsDeviceIdStore(defaults: defaults, secureStore: InMemoryDeviceSecureStore()),
            userDefaults: defaults,
            importLegacyStorage: false
        )
        try client.setup(with: userId)
        return client
    }

    private func makeDatabase() throws -> DatabaseContainer {
        DatabaseContainer.cachedModel = nil
        let database = DatabaseContainer(
            kind: .inMemory,
            shouldResetEphemeralValuesOnStart: false
        )
        let loaded = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                !database.persistentStoreCoordinator.persistentStores.isEmpty
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)
        return database
    }

    private func close(_ database: DatabaseContainer) {
        for context in database.allContext {
            context.performAndWait { context.reset() }
        }
        for store in database.persistentStoreCoordinator.persistentStores {
            try? database.persistentStoreCoordinator.remove(store)
        }
    }

    private func establishPairGroup(
        cid: String,
        sender: MlsClient,
        receiver: MlsClient
    ) throws -> (senderGroup: Group, receiverGroup: Group) {
        let senderGroup = try sender.loadOrCreateGroup(with: cid)
        let kpBytes = try XCTUnwrap(receiver.getKeyPackage())
        let kp = try KeyPackage.fromBytes(data: kpBytes)
        let bundle = try sender.addMember(to: senderGroup, memberKeyPackages: [kp])
        try sender.mergePendingCommit(in: try ChannelId(cid: cid))
        let senderReloaded = try sender.loadGroup(with: cid)
        let tree = senderReloaded.exportRatchetTree()
        let welcome = try XCTUnwrap(bundle.welcome)
        let receiverGroup = try receiver.joinWithWelcome(
            cid: cid,
            welcome: welcome,
            ratchetTree: tree
        )
        return (senderReloaded, receiverGroup)
    }

    private func seedEncryptedMessages(
        cid: String,
        messages: [(id: String, cipher: Data, createdAt: String)],
        in database: DatabaseContainer
    ) throws {
        let messageJSONs = messages.map { item -> String in
            let bytes = item.cipher.map(String.init).joined(separator: ",")
            return """
            {
              "id": "\(item.id)",
              "cid": "\(cid)",
              "type": "regular",
              "user": {"id": "sender", "project_id": "proj"},
              "text": "",
              "mls_ciphertext": [\(bytes)],
              "mls_epoch": 1,
              "group_generation": 0,
              "created_at": "\(item.createdAt)",
              "updated_at": "\(item.createdAt)"
            }
            """
        }
        let lastAt = messages.last?.createdAt ?? "2026-12-16T00:00:00.000Z"
        let json = """
        {
          "channel": {
            "cid": "\(cid)",
            "type": "team",
            "save_message": true,
            "last_message_at": "\(lastAt)",
            "created_at": "2026-12-16T00:00:00.000Z",
            "updated_at": "\(lastAt)",
            "member_count": 2,
            "mls_enabled": true
          },
          "messages": [\(messageJSONs.joined(separator: ","))],
          "read": []
        }
        """
        let payload = try JSONDecoder.default.decode(ChannelPayload.self, from: Data(json.utf8))
        try database.writeAndWait { session in
            _ = try session.saveChannel(payload: payload)
        }
    }

    private func queryJournalMode(at dbPath: String) -> String? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db = handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA journal_mode;", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: cStr).lowercased()
    }

    private func findOpenMlsProviderDbPath(under root: URL) -> String? {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return nil
        }
        for case let url as URL in enumerator {
            if url.pathExtension == "db" && url.lastPathComponent.contains("ermis_mls") {
                return url.path
            }
        }
        return nil
    }

    private struct TestStageBPayload {
        let scopeCid: String
        let group: Group
        let items: [(messageId: String, cipher: Data, payload: E2ePayload)]
        let terminalMessageIds: [String]
    }

    private func runPipelineWorkload(
        workerCount: Int,
        scopeCount: Int,
        messagesPerScope: Int,
        root: URL,
        injectWorkerOverlapDelay: Bool = false
    ) throws -> (
        plaintextsByMessageId: [String: String],
        peakConcurrentWorkers: Int,
        stageBFlushes: Int,
        receiverRoot: URL,
        firstCipherByScope: [String: Data]
    ) {
        let sender = try makeClient(userId: "sender-w\(workerCount)", root: root)
        let receiver = try makeClient(userId: "receiver-w\(workerCount)", root: root)
        let database = try makeDatabase()
        defer {
            try? sender.reset()
            try? receiver.reset()
            close(database)
        }

        let executor = MlsMutationExecutor(label: "test.wave2.k\(workerCount)")
        let leaseCoordinator = MlsScopeLeaseCoordinator()
        executor.scopeLeaseCoordinator = leaseCoordinator
        receiver.installMutationExecutorAssertion { [weak executor] in
            executor?.assertIsExecuting()
        }

        var batchesByScope: [String: [(id: String, cipher: Data, expectedText: String)]] = [:]
        var firstCipherByScope: [String: Data] = [:]

        for s in 0..<scopeCount {
            let cid = String(format: "team:proj:wave2-k%d-scope-%02d", workerCount, s)
            let (senderGroup, _) = try executor.sync(scopeIds: [cid]) {
                try self.establishPairGroup(cid: cid, sender: sender, receiver: receiver)
            }
            var scopeMsgs: [(id: String, cipher: Data, expectedText: String)] = []
            var seedRows: [(id: String, cipher: Data, createdAt: String)] = []
            for m in 0..<messagesPerScope {
                let msgId = String(format: "msg-%02d-%02d", s, m)
                let text = "scope-\(s)-msg-\(m)"
                let cipher = try executor.sync(scopeIds: [cid]) {
                    try sender.encrypt(inputData: Data("{\"text\":\"\(text)\"}".utf8), in: senderGroup)
                }
                scopeMsgs.append((id: msgId, cipher: cipher, expectedText: text))
                seedRows.append((
                    id: msgId,
                    cipher: cipher,
                    createdAt: String(format: "2026-12-16T01:%02d:%02d.000Z", s % 60, m % 60)
                ))
            }
            batchesByScope[cid] = scopeMsgs
            firstCipherByScope[cid] = scopeMsgs[0].cipher
            try seedEncryptedMessages(cid: cid, messages: seedRows, in: database)
        }

        let commitErrorsLock = NSLock()
        var commitErrors: [Error] = []

        let scheduler = MlsParallelSyncScheduler(
            maxDecryptWorkers: workerCount,
            microBatchMaxDelay: 0.025,
            microBatchMaxMessages: 200,
            leaseCoordinator: leaseCoordinator,
            serialCommitDispatcher: { priority, work, onCancel in
                executor.enqueuePreLeased(priority: priority, work: work, onCancel: onCancel)
            },
            stageBCommitHandler: { batch in
                let payloads = batch.compactMap { $0.payload as? TestStageBPayload }
                guard !payloads.isEmpty else { return }
                do {
                    // Layer 4 Step 1: Bulk Core Data commit (2 IN %@ prefetches).
                    var allIds = Set<String>()
                    for scope in payloads {
                        scope.items.forEach { allIds.insert($0.messageId) }
                        scope.terminalMessageIds.forEach { allIds.insert($0) }
                    }
                    try database.writeAndWait { session in
                        let context = try XCTUnwrap(session as? NSManagedObjectContext)
                        let prefetchedMessages = try MessageDTO.load(ids: allIds, context: context)
                        var prefetchedDecrypts = try MessageDecryptDTO.load(messageIds: allIds, context: context)
                        var newestByChannel: [String: MessageDTO] = [:]

                        for scope in payloads {
                            for item in scope.items {
                                let hash = Data(SHA256.hash(data: item.cipher))
                                let saved = try context.saveMessageDecrypt(
                                    payload: item.payload,
                                    messageId: item.messageId,
                                    ciphertextHash: hash,
                                    prefetchedMessages: prefetchedMessages,
                                    prefetchedDecrypts: prefetchedDecrypts,
                                    promotePreview: false
                                )
                                prefetchedDecrypts[item.messageId] = saved
                                if let msg = prefetchedMessages[item.messageId], let ch = msg.channel {
                                    newestByChannel[ch.cid] = msg
                                }
                            }
                            for terminalId in scope.terminalMessageIds {
                                prefetchedMessages[terminalId]?.e2eeTerminalState = .terminalUnavailable
                            }
                        }
                        for (_, newest) in newestByChannel {
                            context.promoteChannelPreviewIfNewer(newest)
                        }
                    }

                    // Layer 4 Step 2: Single WAL SAVEPOINT across all mutated groups in micro-batch!
                    try receiver.saveStatesBatch(of: payloads.map(\.group))
                } catch {
                    commitErrorsLock.lock()
                    commitErrors.append(error)
                    commitErrorsLock.unlock()
                }
            }
        )

        for (cid, msgs) in batchesByScope.sorted(by: { $0.key < $1.key }) {
            scheduler.enqueueScope(cid) { lease, isPriority in
                do {
                    let group = try receiver.loadGroup(with: cid)
                    if injectWorkerOverlapDelay {
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                    let result = try receiver.decryptApplicationBatchDeferred(
                        ciphertexts: msgs.map(\.cipher),
                        in: group
                    )
                    XCTAssertNil(result.failure)
                    XCTAssertEqual(result.messages.count, msgs.count)
                    let decoder = JSONDecoder()
                    let decoded: [(String, Data, E2ePayload)] = try result.messages.enumerated().map { idx, processed in
                        let content = try XCTUnwrap(processed.content)
                        let e2ePayload = try decoder.decode(E2ePayload.self, from: content)
                        return (msgs[idx].id, msgs[idx].cipher, e2ePayload)
                    }
                    let payload = TestStageBPayload(
                        scopeCid: cid,
                        group: group,
                        items: decoded,
                        terminalMessageIds: []
                    )
                    scheduler.submitStageB(.init(
                        scopeCid: cid,
                        lease: lease,
                        messageCount: decoded.count,
                        isPriority: isPriority,
                        payload: payload
                    ))
                } catch {
                    commitErrorsLock.lock()
                    commitErrors.append(error)
                    commitErrorsLock.unlock()
                    lease.release()
                }
            }
        }

        scheduler.waitUntilIdle()
        XCTAssertTrue(commitErrors.isEmpty, "Unexpected pipeline errors: \(commitErrors)")

        var plaintextsByMessageId: [String: String] = [:]
        try database.viewContext.performAndWait {
            database.viewContext.refreshAllObjects()
            for (cid, msgs) in batchesByScope {
                let channelId = try ChannelId(cid: cid)
                let request = MessageDTO.messagesFetchRequest(
                    for: channelId,
                    pageSize: messagesPerScope + 10,
                    sortAscending: true,
                    deletedMessagesVisibility: .alwaysHidden,
                    shouldShowShadowedMessages: false
                )
                let visible = try database.viewContext.fetch(request)
                XCTAssertEqual(visible.count, msgs.count)
                for dto in visible {
                    plaintextsByMessageId[dto.id] = try dto.asModel().text
                }
                let channel = try XCTUnwrap(ChannelDTO.load(cid: channelId, context: database.viewContext))
                XCTAssertEqual(channel.previewMessage?.id, msgs.last?.id)
            }
        }

        // Verify replay rejection (forward secrecy consumed) on disk in WAL SQLite!
        for (cid, firstCipher) in firstCipherByScope {
            try executor.sync(scopeIds: [cid]) {
                let reloaded = try receiver.loadGroup(with: cid)
                let replay = try receiver.decryptApplicationBatchDeferred(ciphertexts: [firstCipher], in: reloaded)
                XCTAssertTrue(replay.messages.isEmpty, "Replay of consumed ciphertext must fail for \(cid)")
                XCTAssertEqual(replay.failure?.failedIndex, 0)
            }
        }

        return (
            plaintextsByMessageId,
            scheduler.peakConcurrentWorkers,
            scheduler.completedStageBFlushes,
            root.appendingPathComponent("receiver-w\(workerCount)", isDirectory: true),
            firstCipherByScope
        )
    }

    // MARK: - (a) K = 1 Kill-Switch vs K = 4 Parallel Execution Parity

    func testKillSwitchK1VsParallelK4ProduceIdenticalPlaintextsCoreDataAndRatchetState() throws {
        let rootK1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave2-k1-\(UUID().uuidString)", isDirectory: true)
        let rootK4 = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave2-k4-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: rootK1)
            try? FileManager.default.removeItem(at: rootK4)
        }

        // Verify clamping semantics on rollout control & scheduler kill-switch.
        XCTAssertEqual(E2eeMlsRolloutControls.clampedMaxDecryptWorkers(0), 1)
        XCTAssertEqual(E2eeMlsRolloutControls.clampedMaxDecryptWorkers(1), 1)
        XCTAssertEqual(E2eeMlsRolloutControls.clampedMaxDecryptWorkers(99), 4)

        let k1Result = try runPipelineWorkload(
            workerCount: 1,
            scopeCount: 8,
            messagesPerScope: 10,
            root: rootK1,
            injectWorkerOverlapDelay: true
        )
        let k4Result = try runPipelineWorkload(
            workerCount: 4,
            scopeCount: 8,
            messagesPerScope: 10,
            root: rootK4,
            injectWorkerOverlapDelay: true
        )

        XCTAssertEqual(k1Result.peakConcurrentWorkers, 1, "K = 1 kill-switch must strictly serialize Stage A")
        XCTAssertGreaterThan(k4Result.peakConcurrentWorkers, 1, "K = 4 must execute distinct scopes concurrently")
        XCTAssertEqual(k1Result.plaintextsByMessageId.count, 80)
        XCTAssertEqual(k1Result.plaintextsByMessageId, k4Result.plaintextsByMessageId)
    }

    // MARK: - (b) Multi-Scope Parallel Stress Test (24 Scopes × 20 Msgs, WAL SQLite Reload & Replay)

    func testMultiScopeParallelStressWalReloadAndReplayRejection() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave2-stress-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let result = try runPipelineWorkload(
            workerCount: 4,
            scopeCount: 24,
            messagesPerScope: 20,
            root: root,
            injectWorkerOverlapDelay: true
        )

        XCTAssertEqual(result.plaintextsByMessageId.count, 24 * 20)
        XCTAssertGreaterThan(result.peakConcurrentWorkers, 1, "Expected concurrent Stage A workers at K = 4")
        for s in 0..<24 {
            for m in 0..<20 {
                let msgId = String(format: "msg-%02d-%02d", s, m)
                XCTAssertEqual(result.plaintextsByMessageId[msgId], "scope-\(s)-msg-\(m)")
            }
        }

        // Reopen fresh Provider(dbPath:) directly from disk to verify WAL durability & replay rejection.
        let dbPath = try XCTUnwrap(findOpenMlsProviderDbPath(under: result.receiverRoot))
        XCTAssertEqual(queryJournalMode(at: dbPath), "wal", "File-backed OpenMLS Provider must run in SQLite WAL mode")
        let reopenedProvider = try Provider.newWithPath(dbPath: dbPath)
        for (cid, firstCipher) in result.firstCipherByScope {
            let group = try Group.loadFromStorage(provider: reopenedProvider, cid: cid)
            let replay = try group.decryptApplicationBatchDeferred(msgs: [firstCipher])
            XCTAssertTrue(replay.messages.isEmpty, "Consumed ciphertext must remain rejected after WAL reopen for \(cid)")
            XCTAssertEqual(replay.failedIndex, 0)
        }
    }

    // MARK: - (c) Foreground Active Scope Preemption

    func testForegroundActiveScopePreemptsQueuedBackgroundScopes() throws {
        let scheduler = MlsParallelSyncScheduler(
            maxDecryptWorkers: 1, // Single worker makes dequeue ordering 100% deterministic.
            microBatchMaxDelay: 0.25,
            microBatchMaxMessages: 10_000
        )

        let orderLock = NSLock()
        var startedOrder: [String] = []
        var committedOrder: [String] = []
        let blockerStarted = expectation(description: "blocker scope started")
        let releaseBlocker = DispatchSemaphore(value: 0)

        scheduler.installStageBCommitHandler { batch in
            orderLock.lock()
            committedOrder.append(contentsOf: batch.map(\.scopeCid))
            orderLock.unlock()
        }

        // Occupy the single worker with scope-blocker so subsequent enqueues queue up.
        scheduler.enqueueScope("scope-blocker") { lease, _ in
            orderLock.lock(); startedOrder.append("scope-blocker"); orderLock.unlock()
            blockerStarted.fulfill()
            releaseBlocker.wait()
            lease.release()
        }
        wait(for: [blockerStarted], timeout: 3)

        for idx in 0..<16 {
            let cid = String(format: "scope-bg-%02d", idx)
            scheduler.enqueueScope(cid) { lease, isPriority in
                orderLock.lock(); startedOrder.append(cid); orderLock.unlock()
                scheduler.submitStageB(.init(
                    scopeCid: cid,
                    lease: lease,
                    messageCount: 1,
                    isPriority: isPriority,
                    payload: cid
                ))
            }
        }

        // Enqueue foreground scope LAST, then mark it active -> MUST jump directly to the front!
        let fgCid = "scope-foreground-active"
        scheduler.enqueueScope(fgCid) { lease, isPriority in
            orderLock.lock(); startedOrder.append(fgCid); orderLock.unlock()
            scheduler.submitStageB(.init(
                scopeCid: fgCid,
                lease: lease,
                messageCount: 1,
                isPriority: isPriority,
                payload: fgCid
            ))
        }
        scheduler.setActiveScope(fgCid)

        releaseBlocker.signal()
        scheduler.waitUntilIdle()

        XCTAssertEqual(startedOrder.first, "scope-blocker")
        XCTAssertEqual(startedOrder.dropFirst().first, fgCid, "Foreground active scope must dequeue immediately ahead of background queue")
        XCTAssertEqual(committedOrder.first, fgCid, "Foreground active scope must flush Stage B immediately ahead of background micro-batch")
    }

    // MARK: - (d) Concurrent Commit / Outbound Send Lease Barrier on Same Scope

    func testConcurrentOutboundSendAndCommitSharePerScopeLeaseWithZeroOverlap() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave2-lease-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sender = try makeClient(userId: "sender-lease", root: root)
        let receiver = try makeClient(userId: "receiver-lease", root: root)
        defer { try? sender.reset(); try? receiver.reset() }

        let cid = "team:proj:lease-barrier-scope"
        let executor = MlsMutationExecutor(label: "test.wave2.lease")
        let leaseCoordinator = MlsScopeLeaseCoordinator()
        executor.scopeLeaseCoordinator = leaseCoordinator
        receiver.installMutationExecutorAssertion { [weak executor] in
            executor?.assertIsExecuting()
        }

        let (senderGroup, _) = try executor.sync(scopeIds: [cid]) {
            try self.establishPairGroup(cid: cid, sender: sender, receiver: receiver)
        }

        let incomingBatches: [[Data]] = try (0..<6).map { batchIdx in
            try (0..<4).map { msgIdx in
                try executor.sync(scopeIds: [cid]) {
                    try sender.encrypt(
                        inputData: Data("{\"text\":\"in-\(batchIdx)-\(msgIdx)\"}".utf8),
                        in: senderGroup
                    )
                }
            }
        }

        let overlapLock = NSLock()
        var activeOnScope = 0
        var peakOnScope = 0
        var decryptedTexts: [String] = []
        var sentCiphertexts: [Data] = []
        var errors: [Error] = []

        func enterScope() {
            overlapLock.lock()
            activeOnScope += 1
            peakOnScope = max(peakOnScope, activeOnScope)
            overlapLock.unlock()
        }
        func leaveScope() {
            overlapLock.lock()
            activeOnScope -= 1
            overlapLock.unlock()
        }

        let scheduler = MlsParallelSyncScheduler(
            maxDecryptWorkers: 4,
            microBatchMaxDelay: 0.025,
            microBatchMaxMessages: 200,
            leaseCoordinator: leaseCoordinator,
            serialCommitDispatcher: { priority, work, onCancel in
                executor.enqueuePreLeased(priority: priority, work: work, onCancel: onCancel)
            },
            stageBCommitHandler: { batch in
                for entry in batch {
                    guard let (group, texts) = entry.payload as? (Group, [String]) else { continue }
                    do {
                        try receiver.saveStatesBatch(of: [group])
                        overlapLock.lock()
                        decryptedTexts.append(contentsOf: texts)
                        overlapLock.unlock()
                    } catch {
                        overlapLock.lock(); errors.append(error); overlapLock.unlock()
                    }
                    leaveScope()
                }
            }
        )

        let allWorkDone = DispatchGroup()
        let concurrentTriggerQueue = DispatchQueue(label: "test.wave2.trigger", attributes: .concurrent)

        // Interleave Stage A/Stage B decrypt batches AND concurrent high-priority outbound sends
        // + self-update commits on the EXACT SAME `scopeCid`.
        for (batchIdx, batchCiphers) in incomingBatches.enumerated() {
            allWorkDone.enter()
            scheduler.enqueueScope(cid, queueKey: "decrypt-\(batchIdx)") { lease, isPriority in
                enterScope()
                do {
                    let group = try receiver.loadGroup(with: cid)
                    let result = try receiver.decryptApplicationBatchDeferred(ciphertexts: batchCiphers, in: group)
                    let decoder = JSONDecoder()
                    let texts = try result.messages.map { processed -> String in
                        let content = try XCTUnwrap(processed.content)
                        return try decoder.decode(E2ePayload.self, from: content).text
                    }
                    scheduler.submitStageB(.init(
                        scopeCid: cid,
                        lease: lease,
                        messageCount: texts.count,
                        isPriority: isPriority,
                        payload: (group, texts),
                        onAfterCommit: { allWorkDone.leave() }
                    ))
                } catch {
                    overlapLock.lock(); errors.append(error); overlapLock.unlock()
                    leaveScope()
                    lease.release()
                    allWorkDone.leave()
                }
            }

            // Fire a concurrent outbound encrypt on the same `cid` via `MlsMutationExecutor`!
            allWorkDone.enter()
            concurrentTriggerQueue.async {
                defer { allWorkDone.leave() }
                do {
                    let outbound = try executor.sync(scopeIds: [cid], priority: .high) { () -> Data in
                        enterScope()
                        defer { leaveScope() }
                        let group = try receiver.loadGroup(with: cid)
                        let ct = try receiver.encrypt(
                            inputData: Data("{\"text\":\"out-\(batchIdx)\"}".utf8),
                            in: group
                        )
                        try receiver.saveState(of: group)
                        return ct
                    }
                    overlapLock.lock(); sentCiphertexts.append(outbound); overlapLock.unlock()
                } catch {
                    overlapLock.lock(); errors.append(error); overlapLock.unlock()
                }
            }
        }

        XCTAssertEqual(allWorkDone.wait(timeout: .now() + 15), .success)
        scheduler.waitUntilIdle()

        XCTAssertTrue(errors.isEmpty, "Unexpected lease/send/decrypt errors: \(errors)")
        XCTAssertEqual(peakOnScope, 1, "Strict per-scope lease must prevent any concurrent access to the same scopeCid")
        XCTAssertEqual(decryptedTexts.count, 24)
        XCTAssertEqual(sentCiphertexts.count, 6)
    }

    // MARK: - (e) Partial-Error Mid-Batch (Healthy Prefix + Option A Terminal + Sibling Isolation)

    func testPartialErrorMidBatchCommitsHealthyPrefixMarksOptionATerminalAndDoesNotBlockSiblingScope() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave2-partial-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sender = try makeClient(userId: "sender-partial", root: root)
        let receiver = try makeClient(userId: "receiver-partial", root: root)
        let database = try makeDatabase()
        defer {
            try? sender.reset()
            try? receiver.reset()
            close(database)
        }

        let cidA = "team:proj:partial-scope-a"
        let cidB = "team:proj:partial-scope-b"
        let executor = MlsMutationExecutor(label: "test.wave2.partial")
        let leaseCoordinator = MlsScopeLeaseCoordinator()
        executor.scopeLeaseCoordinator = leaseCoordinator
        receiver.installMutationExecutorAssertion { [weak executor] in
            executor?.assertIsExecuting()
        }

        let (senderA, _) = try executor.sync(scopeIds: [cidA]) {
            try self.establishPairGroup(cid: cidA, sender: sender, receiver: receiver)
        }
        let (senderB, _) = try executor.sync(scopeIds: [cidB]) {
            try self.establishPairGroup(cid: cidB, sender: sender, receiver: receiver)
        }

        // Scope A: 5 valid + 1 corrupt ciphertext (index 5) + 4 valid (indices 6..9).
        var scopeAMsgs: [(id: String, cipher: Data)] = []
        for idx in 0..<10 {
            if idx == 5 {
                scopeAMsgs.append((id: "a-msg-05-corrupt", cipher: Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02])))
            } else {
                let ct = try executor.sync(scopeIds: [cidA]) {
                    try sender.encrypt(inputData: Data("{\"text\":\"a-\(idx)\"}".utf8), in: senderA)
                }
                scopeAMsgs.append((id: String(format: "a-msg-%02d", idx), cipher: ct))
            }
        }
        try seedEncryptedMessages(
            cid: cidA,
            messages: scopeAMsgs.enumerated().map { idx, item in
                (item.id, item.cipher, String(format: "2026-12-16T03:00:%02d.000Z", idx))
            },
            in: database
        )

        // Sibling Scope B: 10 healthy messages.
        let scopeBMsgs: [(id: String, cipher: Data)] = try (0..<10).map { idx in
            let ct = try executor.sync(scopeIds: [cidB]) {
                try sender.encrypt(inputData: Data("{\"text\":\"b-\(idx)\"}".utf8), in: senderB)
            }
            return (id: String(format: "b-msg-%02d", idx), cipher: ct)
        }
        try seedEncryptedMessages(
            cid: cidB,
            messages: scopeBMsgs.enumerated().map { idx, item in
                (item.id, item.cipher, String(format: "2026-12-16T03:01:%02d.000Z", idx))
            },
            in: database
        )

        let scheduler = MlsParallelSyncScheduler(
            maxDecryptWorkers: 4,
            microBatchMaxDelay: 0.025,
            microBatchMaxMessages: 200,
            leaseCoordinator: leaseCoordinator,
            serialCommitDispatcher: { priority, work, onCancel in
                executor.enqueuePreLeased(priority: priority, work: work, onCancel: onCancel)
            },
            stageBCommitHandler: { batch in
                let payloads = batch.compactMap { $0.payload as? TestStageBPayload }
                guard !payloads.isEmpty else { return }
                var allIds = Set<String>()
                for scope in payloads {
                    scope.items.forEach { allIds.insert($0.messageId) }
                    scope.terminalMessageIds.forEach { allIds.insert($0) }
                }
                try? database.writeAndWait { session in
                    guard let context = session as? NSManagedObjectContext else { return }
                    let prefetchedMessages = try MessageDTO.load(ids: allIds, context: context)
                    var prefetchedDecrypts = try MessageDecryptDTO.load(messageIds: allIds, context: context)
                    for scope in payloads {
                        for item in scope.items {
                            let saved = try context.saveMessageDecrypt(
                                payload: item.payload,
                                messageId: item.messageId,
                                ciphertextHash: Data(SHA256.hash(data: item.cipher)),
                                prefetchedMessages: prefetchedMessages,
                                prefetchedDecrypts: prefetchedDecrypts,
                                promotePreview: false
                            )
                            prefetchedDecrypts[item.messageId] = saved
                        }
                        for terminalId in scope.terminalMessageIds {
                            prefetchedMessages[terminalId]?.e2eeTerminalState = .terminalUnavailable
                        }
                    }
                }
                try? receiver.saveStatesBatch(of: payloads.map(\.group))
            }
        )

        let failedIndexLock = NSLock()
        var observedFailedIndex: Int?
        func enqueueSlice(_ cid: String, slice: ArraySlice<(id: String, cipher: Data)>) {
            guard !slice.isEmpty else { return }
            let items = Array(slice)
            scheduler.enqueueScope(cid) { lease, isPriority in
                do {
                    let group = try receiver.loadGroup(with: cid)
                    let result = try receiver.decryptApplicationBatchDeferred(
                        ciphertexts: items.map(\.cipher),
                        in: group
                    )
                    let decoder = JSONDecoder()
                    let decoded: [(String, Data, E2ePayload)] = try result.messages.enumerated().map { idx, processed in
                        let content = try XCTUnwrap(processed.content)
                        return (items[idx].id, items[idx].cipher, try decoder.decode(E2ePayload.self, from: content))
                    }
                    var terminalIds: [String] = []
                    var remainingSlice: ArraySlice<(id: String, cipher: Data)> = []
                    if let failure = result.failure {
                        failedIndexLock.lock()
                        observedFailedIndex = failure.failedIndex
                        failedIndexLock.unlock()
                        terminalIds.append(items[failure.failedIndex].id)
                        let nextStart = failure.failedIndex + 1
                        if nextStart < items.count {
                            remainingSlice = items[nextStart...]
                        }
                    }
                    let payload = TestStageBPayload(
                        scopeCid: cid,
                        group: group,
                        items: decoded,
                        terminalMessageIds: terminalIds
                    )
                    scheduler.submitStageB(.init(
                        scopeCid: cid,
                        lease: lease,
                        messageCount: decoded.count + terminalIds.count,
                        isPriority: isPriority,
                        payload: payload,
                        onAfterCommit: {
                            if !remainingSlice.isEmpty {
                                enqueueSlice(cid, slice: remainingSlice)
                            }
                        }
                    ))
                } catch {
                    XCTFail("Unexpected error in partial-batch test: \(error)")
                    lease.release()
                }
            }
        }

        enqueueSlice(cidA, slice: scopeAMsgs[...])
        enqueueSlice(cidB, slice: scopeBMsgs[...])
        scheduler.waitUntilIdle()

        XCTAssertEqual(observedFailedIndex, 5, "Batch decrypt must stop cleanly at corrupt index 5 preserving prefix 0..<5")

        try database.viewContext.performAndWait {
            database.viewContext.refreshAllObjects()
            let visibleA = try database.viewContext.fetch(MessageDTO.messagesFetchRequest(
                for: try ChannelId(cid: cidA),
                pageSize: 20,
                sortAscending: true,
                deletedMessagesVisibility: .alwaysHidden,
                shouldShowShadowedMessages: false
            ))
            XCTAssertEqual(visibleA.count, 10)
            for idx in 0..<10 {
                let model = try visibleA[idx].asModel()
                if idx == 5 {
                    XCTAssertEqual(visibleA[idx].e2eeTerminalStateRaw, 1)
                    XCTAssertTrue(model.isEncrypted)
                    XCTAssertEqual(model.encryptedMessageState, .unavailable)
                } else {
                    XCTAssertEqual(visibleA[idx].e2eeTerminalStateRaw, 0)
                    XCTAssertEqual(model.text, "a-\(idx)")
                }
            }

            let visibleB = try database.viewContext.fetch(MessageDTO.messagesFetchRequest(
                for: try ChannelId(cid: cidB),
                pageSize: 20,
                sortAscending: true,
                deletedMessagesVisibility: .alwaysHidden,
                shouldShowShadowedMessages: false
            ))
            XCTAssertEqual(visibleB.count, 10)
            for idx in 0..<10 {
                XCTAssertEqual(try visibleB[idx].asModel().text, "b-\(idx)")
            }
        }
    }

    // MARK: - (f) SQLite WAL Compatibility for MlsReceiveCheckpointStore Export / Restore

    func testReceiveCheckpointStoreSnapshotExportAndRestoreAgainstWalModeProviderDatabase() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave2-wal-cp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sender = try makeClient(userId: "sender-wal", root: root)
        let receiver = try makeClient(userId: "receiver-wal", root: root)
        defer { try? sender.reset(); try? receiver.reset() }

        let receiverRoot = root.appendingPathComponent("receiver-wal", isDirectory: true)
        let providerDbPath = try XCTUnwrap(findOpenMlsProviderDbPath(under: receiverRoot))
        XCTAssertEqual(
            queryJournalMode(at: providerDbPath),
            "wal",
            "OpenMLS file-backed Provider must enable SQLite WAL journal mode"
        )

        let cid = "team:proj:wal-checkpoint-\(UUID().uuidString.lowercased())"
        let (senderGroup, receiverGroup) = try establishPairGroup(cid: cid, sender: sender, receiver: receiver)

        let ciphertexts = try (1...5).map { idx in
            try sender.encrypt(inputData: Data("{\"text\":\"wal-msg-\(idx)\"}".utf8), in: senderGroup)
        }

        // 1. Capture receive checkpoint + export standalone LKG snapshot while WAL DB is live
        //    via the native `Provider` connection (zero cross-engine WAL unlink hazard).
        XCTAssertTrue(receiver.captureReceiveCheckpoint(cid: cid, group: receiverGroup))
        let receiverProvider = try XCTUnwrap(receiver.primaryProviderForTesting)
        let standaloneStore = try MlsReceiveCheckpointStore(
            databaseURL: root.appendingPathComponent("standalone-wal-cp.sqlite")
        )
        defer { standaloneStore.close() }
        let exportedSnapshot = try XCTUnwrap(
            standaloneStore.exportGroupSnapshotData(provider: receiverProvider, groupId: receiverGroup.groupId()),
            "MlsReceiveCheckpointStore must export a consistent snapshot from a live WAL-mode Provider DB"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: providerDbPath + "-wal"),
            "OpenMLS WAL sidecar must remain linked on disk after native snapshot export"
        )

        // 2. Decrypt batch via Wave 2 lock-free API and commit via WAL SAVEPOINT (`saveStatesBatch`).
        let firstPass = try receiver.decryptApplicationBatchDeferred(ciphertexts: ciphertexts, in: receiverGroup)
        XCTAssertNil(firstPass.failure)
        XCTAssertEqual(firstPass.messages.count, 5)
        try receiver.saveStatesBatch(of: [receiverGroup])

        // 3. Confirm WAL persistence consumed the ratchet keys.
        let afterSave = try receiver.loadGroup(with: cid)
        let replayBlocked = try receiver.decryptApplicationBatchDeferred(ciphertexts: [ciphertexts[0]], in: afterSave)
        XCTAssertTrue(replayBlocked.messages.isEmpty)
        XCTAssertEqual(replayBlocked.failure?.failedIndex, 0)

        // 4. Roll back via `rollbackReceiveCheckpointIfSafe` against the live WAL DB and re-decrypt cleanly!
        XCTAssertTrue(receiver.rollbackReceiveCheckpointIfSafe(cid: cid, group: afterSave))
        let rolledBack = try receiver.loadGroup(with: cid)
        let secondPass = try receiver.decryptApplicationBatchDeferred(ciphertexts: ciphertexts, in: rolledBack)
        XCTAssertNil(secondPass.failure)
        XCTAssertEqual(secondPass.messages.count, 5)
        try receiver.saveStatesBatch(of: [rolledBack])

        // 5. Restore exported JSON snapshot directly via `restoreGroupSnapshotData` against live WAL DB.
        XCTAssertTrue(
            standaloneStore.restoreGroupSnapshotData(
                provider: receiverProvider,
                groupId: receiverGroup.groupId(),
                payload: exportedSnapshot
            ),
            "MlsReceiveCheckpointStore must atomically restore snapshot rows into live WAL-mode Provider DB"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: providerDbPath + "-wal"),
            "OpenMLS WAL sidecar must remain linked on disk after native snapshot restore"
        )
        let restoredFromSnapshot = try receiver.loadGroup(with: cid)
        let thirdPass = try receiver.decryptApplicationBatchDeferred(ciphertexts: ciphertexts, in: restoredFromSnapshot)
        XCTAssertNil(thirdPass.failure)
        XCTAssertEqual(thirdPass.messages.count, 5)
    }

    // MARK: - (g) Round 2 -> Round 3 Perf: Non-Mutating Terminal Error Classification & Batched Durable Inbox

    func testClassifyNonMutatingTerminalBatchDecryptFailureDistinguishesSecretReuseAndSameEpochLkg() {
        let reuse = E2eRepository.classifyNonMutatingTerminalBatchDecryptFailure(
            errorCode: "SecretReuseError",
            errorMessage: "requested secret was deleted",
            localEpoch: 5,
            incomingEpoch: 5
        )
        XCTAssertTrue(reuse.isTerminal)
        XCTAssertEqual(reuse.category, "already_consumed")

        let consumed = E2eRepository.classifyNonMutatingTerminalBatchDecryptFailure(
            errorCode: "MessageAlreadyConsumed",
            errorMessage: nil,
            localEpoch: 5,
            incomingEpoch: 5
        )
        XCTAssertTrue(consumed.isTerminal)
        XCTAssertEqual(consumed.category, "already_consumed")

        let pastTooDistant = E2eRepository.classifyNonMutatingTerminalBatchDecryptFailure(
            errorCode: "TooDistantInThePast",
            errorMessage: nil,
            localEpoch: 10,
            incomingEpoch: 4
        )
        XCTAssertTrue(pastTooDistant.isTerminal)
        XCTAssertEqual(pastTooDistant.category, "past_epoch_unavailable")

        // Same-epoch TooDistantInThePast MUST remain non-terminal in-batch so bounded same-epoch LKG self-rescue can run.
        let sameEpochTooDistant = E2eRepository.classifyNonMutatingTerminalBatchDecryptFailure(
            errorCode: "TooDistantInThePast",
            errorMessage: nil,
            localEpoch: 10,
            incomingEpoch: 10
        )
        XCTAssertFalse(sameEpochTooDistant.isTerminal)

        let futureErr = E2eRepository.classifyNonMutatingTerminalBatchDecryptFailure(
            errorCode: "TooDistantInTheFuture",
            errorMessage: nil,
            localEpoch: 10,
            incomingEpoch: 10
        )
        XCTAssertFalse(futureErr.isTerminal)
    }

    func testDurableInboxBatchPersistAndMultiScopeBatchApplyCommitsAtomicallyWithOptionATerminal() throws {
        let database = try makeDatabase()
        defer { close(database) }
        let store = E2eeDurableInboxStore(database: database)
        let accountId = "acc-batch-opt"
        let scopeA = "team:proj:batch-scope-a"
        let scopeB = "team:proj:batch-scope-b"
        let scopeBad = "team:proj:batch-scope-bad"

        func makeAppEnvelope(scopeCid: String, eventId: String, msgId: String, createdAt: String) throws -> E2eSyncEventEnvelope {
            let json = """
            {
              "event_id": "\(eventId)",
              "type": "application",
              "created_at": "\(createdAt)",
              "data": {
                "id": "\(msgId)",
                "cid": "\(scopeCid)",
                "type": "regular",
                "content_type": "text",
                "mls_ciphertext": [1, 2, 3, 4],
                "mls_epoch": 1,
                "group_generation": 0,
                "created_at": "\(createdAt)"
              }
            }
            """
            return try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: Data(json.utf8))
        }

        let envA1 = try makeAppEnvelope(scopeCid: scopeA, eventId: "ev-a-1", msgId: "msg-a-1", createdAt: "2026-12-16T04:00:01.000Z")
        let envA2 = try makeAppEnvelope(scopeCid: scopeA, eventId: "ev-a-2", msgId: "msg-a-2", createdAt: "2026-12-16T04:00:02.000Z")
        let envB1 = try makeAppEnvelope(scopeCid: scopeB, eventId: "ev-b-1", msgId: "msg-b-1", createdAt: "2026-12-16T04:00:03.000Z")

        try seedEncryptedMessages(
            cid: scopeA,
            messages: [
                ("msg-a-1", Data([1, 2, 3, 4]), "2026-12-16T04:00:01.000Z"),
                ("msg-a-2", Data([1, 2, 3, 4]), "2026-12-16T04:00:02.000Z"),
            ],
            in: database
        )
        try seedEncryptedMessages(
            cid: scopeB,
            messages: [
                ("msg-b-1", Data([1, 2, 3, 4]), "2026-12-16T04:00:03.000Z"),
            ],
            in: database
        )

        let persistResults = store.persistPagesBatch(
            accountId: accountId,
            pages: [
                .init(
                    scopeCid: scopeA,
                    events: [envA1, envA2],
                    hasMore: false,
                    nextCursor: .init(createdAt: envA2.createdAtRaw, eventId: envA2.eventId),
                    allowFilteredNextCursor: false
                ),
                .init(
                    scopeCid: scopeB,
                    events: [envB1],
                    hasMore: false,
                    nextCursor: .init(createdAt: envB1.createdAtRaw, eventId: envB1.eventId),
                    allowFilteredNextCursor: false
                ),
                // Invalid pagination (hasMore == true with nil nextCursor) must fail ONLY scopeBad!
                .init(
                    scopeCid: scopeBad,
                    events: [],
                    hasMore: true,
                    nextCursor: nil,
                    allowFilteredNextCursor: false
                ),
            ]
        )

        if case .success(let resA) = persistResults[scopeA] {
            XCTAssertEqual(resA.insertedEvents.count, 2)
        } else {
            XCTFail("scopeA must succeed in persistPagesBatch")
        }
        if case .success(let resB) = persistResults[scopeB] {
            XCTAssertEqual(resB.insertedEvents.count, 1)
        } else {
            XCTFail("scopeB must succeed in persistPagesBatch")
        }
        if case .failure = persistResults[scopeBad] {
            // Expected per-scope isolation
        } else {
            XCTFail("scopeBad must fail invalidPagination without aborting healthy siblings")
        }

        // Apply scopeA (1 decrypted + 1 SecretReuseError terminal) & scopeB (1 decrypted) in ONE Core Data tx.
        let applyErrors = store.markBatchScopesApplied(
            accountId: accountId,
            scopes: [
                .init(scopeCid: scopeA, entries: [
                    .decrypted(envA1),
                    .terminalFailed(envelope: envA2, category: "already_consumed", details: "SecretReuseError"),
                ]),
                .init(scopeCid: scopeB, entries: [
                    .decrypted(envB1),
                ]),
            ],
            terminalMessageIds: ["msg-a-2"]
        )
        XCTAssertTrue(applyErrors.isEmpty, "Multi-scope batch apply must succeed with 0 errors: \(applyErrors)")

        XCTAssertTrue(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeA).isEmpty)
        XCTAssertTrue(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeB).isEmpty)

        try database.viewContext.performAndWait {
            database.viewContext.refreshAllObjects()
            let msgA2 = try XCTUnwrap(MessageDTO.load(id: "msg-a-2", context: database.viewContext))
            XCTAssertEqual(msgA2.e2eeTerminalStateRaw, 1, "Terminal failed message must be marked Option A terminalUnavailable")
            let msgA1 = try XCTUnwrap(MessageDTO.load(id: "msg-a-1", context: database.viewContext))
            XCTAssertEqual(msgA1.e2eeTerminalStateRaw, 0)
        }
    }
}
