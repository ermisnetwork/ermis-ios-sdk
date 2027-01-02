//
// Copyright 2026 Ermis Inc.
//

import CoreData
import CryptoKit
import Foundation
import XCTest
import open_mls_ios
@testable import ErmisChat

final class B07UnifiedSyncSchedulerTests: XCTestCase {

    // MARK: - Deterministic Test Doubles

    private final class AtomicFakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var currentMs: Int64
        private var currentWallSeconds: Int64

        init(initialMs: Int64 = 10_000, initialWallSeconds: Int64 = 1_767_225_600) {
            self.currentMs = initialMs
            self.currentWallSeconds = initialWallSeconds
        }

        func nowMs() -> Int64 {
            lock.lock(); defer { lock.unlock() }
            return currentMs
        }

        func wallSeconds() -> Int64 {
            lock.lock(); defer { lock.unlock() }
            return currentWallSeconds
        }

        func advance(byMs delta: Int64) {
            lock.lock()
            currentMs += delta
            currentWallSeconds += delta / 1_000
            lock.unlock()
        }
    }

    private final class ThreadSafeBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value

        init(_ initial: Value) {
            self.storage = initial
        }

        func withValue<T>(_ body: (inout Value) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&storage)
        }

        var value: Value {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private actor AsyncGate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { cont in
                if isOpen {
                    cont.resume()
                } else {
                    waiters.append(cont)
                }
            }
        }

        func open() {
            guard !isOpen else { return }
            isOpen = true
            let toResume = waiters
            waiters.removeAll()
            for cont in toResume {
                cont.resume()
            }
        }
    }

    private final class MockSecureStore: MlsDeviceIdSecureStoring {
        private let lock = NSLock()
        var values: [UserId: String] = [:]
        func load(userId: UserId) throws -> String? {
            lock.lock(); defer { lock.unlock() }
            return values[userId]
        }
        func save(deviceId: String, userId: UserId) throws {
            lock.lock(); defer { lock.unlock() }
            values[userId] = deviceId
        }
        func remove(userId: UserId) throws {
            lock.lock(); defer { lock.unlock() }
            values.removeValue(forKey: userId)
        }
    }

    private final class B07FixtureURLProtocol: URLProtocol {
        static let lock = NSLock()
        static var handlers: [String: (URLRequest) throws -> (Int, [String: String], Data)] = [:]

        static func register(
            host: String,
            handler: @escaping (URLRequest) throws -> (Int, [String: String], Data)
        ) {
            lock.lock()
            handlers[host] = handler
            lock.unlock()
        }

        static func unregister(host: String) {
            lock.lock()
            handlers.removeValue(forKey: host)
            lock.unlock()
        }

        override class func canInit(with request: URLRequest) -> Bool {
            guard let host = request.url?.host else { return false }
            lock.lock()
            let has = handlers[host] != nil
            lock.unlock()
            return has
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        private static func readBody(from request: URLRequest) -> Data? {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return nil }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read > 0 { data.append(buffer, count: read) } else { break }
            }
            return data.isEmpty ? nil : data
        }

        override func startLoading() {
            guard let url = request.url, let host = url.host else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            Self.lock.lock()
            let handler = Self.handlers[host]
            Self.lock.unlock()
            guard let handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
                return
            }
            var normalized = request
            if normalized.httpBody == nil, let streamed = Self.readBody(from: request) {
                normalized.httpBody = streamed
            }
            do {
                let (status, extraHeaders, data) = try handler(normalized)
                var headers = ["Content-Type": "application/json"]
                for (k, v) in extraHeaders { headers[k] = v }
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: status,
                    httpVersion: nil,
                    headerFields: headers
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private final class B07FixtureRequestEncoder: DefaultRequestEncoder {
        override func encodeRequest<ResponsePayload: Decodable>(
            for endpoint: Endpoint<ResponsePayload>,
            completion: @escaping (Result<URLRequest, Error>) -> Void
        ) {
            do {
                var request = URLRequest(url: baseURL.appendingPathComponent(endpoint.path.value))
                request.httpMethod = endpoint.method.rawValue
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue(E2eeByteWireFormat.headerValue, forHTTPHeaderField: E2eeByteWireFormat.headerName)
                for (key, value) in endpoint.headers {
                    request.setValue(value, forHTTPHeaderField: key)
                }
                if let retained = endpoint.localRetainedRequestBody {
                    request.httpBody = retained
                } else if endpoint.method != .get, let body = endpoint.body {
                    if let data = body as? Data {
                        request.httpBody = data
                    } else {
                        request.httpBody = try JSONEncoder.ermis.encode(AnyEncodable(body))
                    }
                }
                completion(.success(request))
            } catch {
                completion(.failure(error))
            }
        }
    }

    private func makeFixtureAPIClient(host: String, telemetry: SyncStartupTelemetry? = nil) throws -> APIClient {
        let baseURL = try XCTUnwrap(URL(string: "https://\(host)"))
        let encoder = B07FixtureRequestEncoder(
            baseURL: baseURL,
            authURL: baseURL,
            stickerURL: baseURL,
            apiKey: APIKey("b07-test-key")
        )
        let decoder = DefaultRequestDecoder()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [B07FixtureURLProtocol.self]
        let api = APIClient(
            sessionConfiguration: config,
            requestEncoder: encoder,
            requestDecoder: decoder,
            uploader: ErmisUploader(
                uploadClient: ErmisUploadClient(
                    encoder: encoder,
                    decoder: decoder,
                    sessionConfiguration: config
                )
            ),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: config))
        )
        api.syncStartupTelemetry = telemetry
        return api
    }

    private func makeInMemoryDatabase() -> DatabaseContainer {
        let db = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                !db.persistentStoreCoordinator.persistentStores.isEmpty
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)
        return db
    }

    // MARK: - Matrix 1: Dedup & Coalesce (10 Callers -> 1 HTTP + Batch Merge + Lane Isolation)

    func testMatrix1DedupTenParallelCallersSingleFlightAndLaneCursorIsolation() async throws {
        let scheduler = UnifiedSyncScheduler(
            config: UnifiedSyncSchedulerConfig(maxTotalSlots: 4, reservedForegroundSlots: 2)
        )
        let startedGate = AsyncGate()
        let releaseGate = AsyncGate()
        let httpCount = ThreadSafeBox(0)

        // 1. 10 parallel global_sync callers with identical key -> strictly 1 outbound HTTP execution.
        let globalTasks = (0..<10).map { _ in
            Task {
                try await scheduler.schedule(
                    SyncJobRequest(
                        syncKind: .globalSync,
                        trigger: .manualRefresh,
                        scopes: ["team:proj:ch1", "team:proj:ch2"],
                        cursorKey: "cursor-v1"
                    )
                ) { _ in
                    httpCount.withValue { $0 += 1 }
                    await startedGate.open()
                    await releaseGate.wait()
                    return SyncExecutionResult(returnedEvents: 7, httpStatus: 200)
                }
            }
        }

        await startedGate.wait()
        // Allow all remaining concurrent callers to enter the actor and coalesce onto the active flight.
        try await Task.sleep(nanoseconds: 30_000_000)
        await releaseGate.open()

        var outcomes: [SyncJobOutcome] = []
        for task in globalTasks {
            outcomes.append(try await task.value)
        }
        XCTAssertEqual(httpCount.value, 1, "10 concurrent identical callers must issue strictly 1 HTTP request")
        XCTAssertEqual(outcomes.count, 10)
        XCTAssertTrue(outcomes.allSatisfy { $0.returnedEvents == 7 && $0.httpStatus == 200 })
        XCTAssertEqual(outcomes.filter(\.wasCoalesced).count, 9)
        XCTAssertTrue(outcomes.allSatisfy { $0.coalescedCount == 9 })

        // 2. Active-superset coverage: websocket_reconnect (16 scopes) + concurrent channel_open (scope #1) -> 1 HTTP!
        let reconnectStarted = AsyncGate()
        let reconnectRelease = AsyncGate()
        let supersetHttp = ThreadSafeBox(0)
        let sixteenScopes = (0..<16).map { "team:proj:s\($0)" }

        let reconnectTask = Task {
            try await scheduler.schedule(
                SyncJobRequest(
                    syncKind: .globalSync,
                    trigger: .websocketReconnect,
                    scopes: sixteenScopes,
                    cursorKey: "c-16"
                )
            ) { _ in
                supersetHttp.withValue { $0 += 1 }
                await reconnectStarted.open()
                await reconnectRelease.wait()
                return SyncExecutionResult(returnedEvents: 4, httpStatus: 200)
            }
        }

        await reconnectStarted.wait()
        let channelOpenTask = Task {
            try await scheduler.schedule(
                SyncJobRequest(
                    syncKind: .globalSync,
                    trigger: .channelOpen,
                    scopes: ["team:proj:s0"],
                    cursorKey: ""
                )
            ) { _ in
                supersetHttp.withValue { $0 += 1 }
                return SyncExecutionResult(returnedEvents: 99, httpStatus: 200)
            }
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await reconnectRelease.open()

        let reconnectRes = try await reconnectTask.value
        let openRes = try await channelOpenTask.value
        XCTAssertEqual(supersetHttp.value, 1, "channel_open covered by active websocket_reconnect must coalesce to 1 HTTP")
        XCTAssertTrue(openRes.wasCoalesced)
        XCTAssertEqual(openRes.returnedEvents, 4)
        XCTAssertEqual(reconnectRes.coalescedCount, 1)

        // 3. Strict lane & cursor isolation: global_sync, channel_sync, and e2ee_scope_sync for SAME cid MUST NOT merge!
        let laneHits = ThreadSafeBox<[SyncTelemetryKind]>([])
        let laneBarrier = AsyncGate()
        let sameCid = "team:proj:isolated-lanes"

        let gTask = Task {
            try await scheduler.schedule(
                SyncJobRequest(syncKind: .globalSync, trigger: .manualRefresh, scopes: [sameCid], cursorKey: "k1")
            ) { ctx in
                laneHits.withValue { $0.append(ctx.syncKind) }
                await laneBarrier.wait()
                return SyncExecutionResult(returnedEvents: 1, httpStatus: 200)
            }
        }
        let cTask = Task {
            try await scheduler.schedule(
                SyncJobRequest(syncKind: .channelSync, trigger: .channelGap, scopes: [sameCid], cursorKey: "k1")
            ) { ctx in
                laneHits.withValue { $0.append(ctx.syncKind) }
                await laneBarrier.wait()
                return SyncExecutionResult(returnedEvents: 2, httpStatus: 200)
            }
        }
        let eTask = Task {
            try await scheduler.schedule(
                SyncJobRequest(syncKind: .e2eeScopeSync, trigger: .channelGap, scopes: [sameCid], cursorKey: "k1", batchable: false)
            ) { ctx in
                laneHits.withValue { $0.append(ctx.syncKind) }
                await laneBarrier.wait()
                return SyncExecutionResult(returnedEvents: 3, httpStatus: 200)
            }
        }

        try await Task.sleep(nanoseconds: 30_000_000)
        await laneBarrier.open()
        let (gRes, cRes, eRes) = try await (gTask.value, cTask.value, eTask.value)
        XCTAssertEqual(Set(laneHits.value), Set([.globalSync, .channelSync, .e2eeScopeSync]))
        XCTAssertEqual(laneHits.value.count, 3, "Separate sync kinds must NEVER dedup or satisfy one another")
        XCTAssertEqual(gRes.returnedEvents, 1)
        XCTAssertEqual(cRes.returnedEvents, 2)
        XCTAssertEqual(eRes.returnedEvents, 3)
    }

    func testMatrix1PendingE2eeScopeSyncBatchCoalescingUpToMaxBatchScopes() async throws {
        // 2 total slots, 1 reserved foreground -> 1 background slot so queued P3 e2ee_scope_sync jobs batch cleanly!
        let scheduler = UnifiedSyncScheduler(
            config: UnifiedSyncSchedulerConfig(
                maxTotalSlots: 2,
                reservedForegroundSlots: 1,
                maxBatchScopes: 20
            )
        )
        let blockerStarted = AsyncGate()
        let blockerRelease = AsyncGate()

        // Hold the single background slot so all 25 incoming P3 e2ee_scope_sync jobs accumulate in pendingQueue.
        let blocker = Task {
            try await scheduler.schedule(
                SyncJobRequest(
                    syncKind: .globalSync,
                    trigger: .coldLogin,
                    priority: .p3Low,
                    scopes: ["team:proj:blocker"]
                )
            ) { _ in
                await blockerStarted.open()
                await blockerRelease.wait()
                return SyncExecutionResult(returnedEvents: 0, httpStatus: 200)
            }
        }
        await blockerStarted.wait()

        let batchSizes = ThreadSafeBox<[Int]>([])
        var scopeTasks: [Task<SyncJobOutcome, Error>] = []
        for idx in 0..<25 {
            let cid = String(format: "team:proj:batch-%02d", idx)
            let cursor = ScopeSyncCursorPayload(
                createdAt: "2026-12-30T10:00:00.000000Z",
                eventId: ExternalJoinAcceptanceCursorPayload.zeroEventId
            )
            scopeTasks.append(Task {
                try await scheduler.schedule(
                    SyncJobRequest(
                        syncKind: .e2eeScopeSync,
                        trigger: .coldLogin,
                        priority: .p3Low,
                        scopes: [cid],
                        cursorKey: "c-\(idx)",
                        scopeCursors: [cid: cursor],
                        batchable: true
                    )
                ) { ctx in
                    batchSizes.withValue { $0.append(ctx.scopes.count) }
                    return SyncExecutionResult(returnedEvents: ctx.scopes.count, httpStatus: 200)
                }
            })
        }

        // Ensure all 25 jobs entered pendingQueue before releasing the background blocker.
        for _ in 0..<40 {
            if await scheduler.snapshot().pendingCount == 25 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let queuedSnap = await scheduler.snapshot()
        XCTAssertEqual(queuedSnap.pendingCount, 25)

        await blockerRelease.open()
        _ = try await blocker.value
        for task in scopeTasks {
            let res = try await task.value
            XCTAssertEqual(res.httpStatus, 200)
        }

        // 25 queued single-scope P3 jobs with maxBatchScopes = 20 MUST merge into 2 batched requests: [20, 5]!
        XCTAssertEqual(batchSizes.value.sorted(by: >), [20, 5])
        let finalBatchSnap = await scheduler.snapshot()
        XCTAssertGreaterThanOrEqual(finalBatchSnap.totalBatchMerged, 23)
    }

    // MARK: - Matrix 2: Foreground Preemption (P0 vs 100 P3 Jobs + Reserved Foreground Slot + P4 Pause)

    func testMatrix2ForegroundP0Preempts100QueuedP3JobsViaReservedForegroundSlot() async throws {
        let scheduler = UnifiedSyncScheduler(
            config: UnifiedSyncSchedulerConfig(maxTotalSlots: 4, reservedForegroundSlots: 2)
        )
        let bgRelease = AsyncGate()
        let bgRunningCount = ThreadSafeBox(0)
        let bgFinishedCount = ThreadSafeBox(0)
        let p4RanWhileHighWaiting = ThreadSafeBox(false)
        let p0CompletedBeforeBgReleased = ThreadSafeBox(false)
        let p0Stages = ThreadSafeBox<[String]>([])

        // Enqueue 100 P3 background channels (2 occupy background slots, 98 stay queued).
        var bgTasks: [Task<SyncJobOutcome, Error>] = []
        for idx in 0..<100 {
            let cid = "team:proj:bg-\(idx)"
            bgTasks.append(Task {
                try await scheduler.schedule(
                    SyncJobRequest(
                        syncKind: .e2eeScopeSync,
                        trigger: .coldLogin,
                        priority: .p3Low,
                        scopes: [cid],
                        batchable: false
                    )
                ) { _ in
                    bgRunningCount.withValue { $0 += 1 }
                    await bgRelease.wait()
                    bgFinishedCount.withValue { $0 += 1 }
                    return SyncExecutionResult(returnedEvents: 0, httpStatus: 200)
                }
            })
        }

        // Wait until both background slots (maxTotalSlots 4 - reservedForegroundSlots 2 = 2) are occupied.
        for _ in 0..<40 {
            let snap = await scheduler.snapshot()
            if snap.activeBackgroundCount == 2 && snap.pendingCount == 98 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let preSnap = await scheduler.snapshot()
        XCTAssertEqual(preSnap.activeBackgroundCount, 2, "P3 must never exceed maxTotalSlots - reservedForegroundSlots")
        XCTAssertEqual(preSnap.activeTotalCount, 2, "Reserved foreground slots must remain free for P0/P1")

        // Enqueue a P4 maintenance job and verify it does NOT run ahead of P0/P1 or steal reserved slots.
        let p4Task = Task {
            try await scheduler.schedule(
                SyncJobRequest(
                    syncKind: .globalSync,
                    trigger: .periodicPoll,
                    priority: .p4Maintenance,
                    scopes: ["team:proj:maintenance"]
                )
            ) { _ in
                if !p0CompletedBeforeBgReleased.value {
                    p4RanWhileHighWaiting.withValue { $0 = true }
                }
                return SyncExecutionResult(returnedEvents: 0, httpStatus: 200)
            }
        }

        // User opens channel #99 and hits send_blocked -> Rule 8 promotes GroupInfo -> ExternalJoin -> ScopeSync to P0!
        let startTime = ProcessInfo.processInfo.systemUptime
        let p0Outcome = try await scheduler.promoteChannelReadiness(
            cid: "team:proj:channel-99",
            trigger: .sendBlocked
        ) { ctx in
            XCTAssertEqual(ctx.priority, .p0Critical)
            p0Stages.withValue { $0.append(contentsOf: ["group_info", "external_join", "scope_sync"]) }
            return SyncExecutionResult(returnedEvents: 1, httpStatus: 200)
        }
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - startTime) * 1_000.0
        p0CompletedBeforeBgReleased.withValue { $0 = true }

        // Channel #99 MUST finish immediately while all 100 P3 jobs are STILL held/queued (0 P3 finished)!
        XCTAssertEqual(p0Outcome.returnedEvents, 1)
        XCTAssertEqual(p0Stages.value, ["group_info", "external_join", "scope_sync"])
        XCTAssertEqual(bgFinishedCount.value, 0, "P0 must execute via Reserved Foreground Slot without waiting for P3 jobs")
        XCTAssertLessThan(elapsedMs, 3_000.0, "Time to first ready/send must stay well below 3.0s")
        XCTAssertFalse(p4RanWhileHighWaiting.value, "P4 maintenance must pause while P0 is active/waiting")

        // Now release background P3 jobs and drain cleanly.
        await bgRelease.open()
        for task in bgTasks { _ = try await task.value }
        _ = try await p4Task.value
        XCTAssertEqual(bgFinishedCount.value, 100)
    }

    // MARK: - Matrix 3: Reconnect Storm Debounce (5 Flaps in 1s -> 1 Wave, 0 HTTP 429)

    func testMatrix3ReconnectStormDebounceFiveFlapsCollapseIntoSingleWaveZero429() async throws {
        let scheduler = UnifiedSyncScheduler(
            config: UnifiedSyncSchedulerConfig(
                maxTotalSlots: 4,
                reservedForegroundSlots: 2,
                reconnectDebounceMs: 120
            )
        )
        let httpCalls = ThreadSafeBox(0)
        let http429Count = ThreadSafeBox(0)

        var flapTasks: [Task<SyncJobOutcome, Error>] = []
        // Simulate 5 rapid disconnect/reconnect flaps spaced 25ms apart (< 120ms debounce window).
        for flap in 0..<5 {
            flapTasks.append(Task {
                try await scheduler.scheduleReconnectSync(
                    syncKind: .globalSync,
                    scopes: ["team:proj:ch-\(flap % 2)"],
                    cursorKey: "reconnect-cursor"
                ) { _ in
                    let count = httpCalls.withValue { c -> Int in
                        c += 1
                        return c
                    }
                    if count > 1 {
                        http429Count.withValue { $0 += 1 }
                    }
                    return SyncExecutionResult(returnedEvents: 3, httpStatus: 200)
                }
            })
            if flap < 4 {
                try await Task.sleep(nanoseconds: 25_000_000)
            }
        }

        var outcomes: [SyncJobOutcome] = []
        for task in flapTasks {
            outcomes.append(try await task.value)
        }

        XCTAssertEqual(httpCalls.value, 1, "5 reconnect flaps within debounce window must emit strictly 1 reconnect sync wave")
        XCTAssertEqual(http429Count.value, 0, "Zero HTTP 429 on debounced reconnect storm")
        XCTAssertEqual(outcomes.count, 5)
        XCTAssertTrue(outcomes.allSatisfy { $0.returnedEvents == 3 && $0.httpStatus == 200 })
        XCTAssertEqual(outcomes.filter(\.wasCoalesced).count, 4)
    }

    // MARK: - Matrix 4: Account / Session Switch Cancellation (50 Jobs -> 0 Cross-Account Writes)

    func testMatrix4SessionSwitchCancels50JobsAndDiscardsLateStaleEpochWrites() async throws {
        let scheduler = UnifiedSyncScheduler(
            config: UnifiedSyncSchedulerConfig(
                maxTotalSlots: 4,
                reservedForegroundSlots: 2,
                reconnectDebounceMs: 500
            )
        )
        let inFlightRelease = AsyncGate()
        let activeAccount = ThreadSafeBox("account-A")
        let crossAccountWrites = ThreadSafeBox(0)
        let accountBWrites = ThreadSafeBox(0)

        let epochA = await scheduler.currentSessionEpoch
        var accountATasks: [Task<Result<SyncJobOutcome, Error>, Never>] = []

        // Launch 50 jobs (4 in-flight + 41 queued + 5 debouncing reconnects) under Account A.
        for idx in 0..<45 {
            accountATasks.append(Task {
                do {
                    let outcome = try await scheduler.schedule(
                        SyncJobRequest(
                            syncKind: .e2eeScopeSync,
                            trigger: idx < 4 ? .channelOpen : .coldLogin,
                            priority: idx < 4 ? .p1High : .p3Low,
                            scopes: ["team:proj:acctA-\(idx)"],
                            batchable: false
                        )
                    ) { ctx in
                        await inFlightRelease.wait()
                        // Simulate a late response arriving AFTER account switch: only write if epoch matches!
                        let currentEpoch = await scheduler.currentSessionEpoch
                        if ctx.sessionEpoch == currentEpoch && activeAccount.value != "account-A" {
                            crossAccountWrites.withValue { $0 += 1 }
                        }
                        return SyncExecutionResult(returnedEvents: 1, httpStatus: 200)
                    }
                    // Post-await persistence guard: cancelled tasks MUST never reach here!
                    if activeAccount.value != "account-A" {
                        crossAccountWrites.withValue { $0 += 1 }
                    }
                    return .success(outcome)
                } catch {
                    return .failure(error)
                }
            })
        }
        for idx in 0..<5 {
            accountATasks.append(Task {
                do {
                    let outcome = try await scheduler.scheduleReconnectSync(
                        syncKind: .globalSync,
                        scopes: ["team:proj:acctA-deb-\(idx)"]
                    ) { _ in
                        SyncExecutionResult(returnedEvents: 1, httpStatus: 200)
                    }
                    if activeAccount.value != "account-A" {
                        crossAccountWrites.withValue { $0 += 1 }
                    }
                    return .success(outcome)
                } catch {
                    return .failure(error)
                }
            })
        }

        // Wait until slots are full and pending/debouncing jobs are populated.
        for _ in 0..<40 {
            let snap = await scheduler.snapshot()
            if snap.activeTotalCount == 4 && snap.pendingCount >= 40 && snap.debouncingCount == 1 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        // Switch account / WS 4003 / logout -> advanceSessionEpoch!
        activeAccount.withValue { $0 = "account-B" }
        let epochB = await scheduler.advanceSessionEpoch(reason: "ws_4003_unauthorized")
        XCTAssertEqual(epochB, epochA + 1)

        // Release detached in-flight Account A tasks to prove late completions are completely ignored.
        await inFlightRelease.open()

        var cancelledCount = 0
        for task in accountATasks {
            let res = await task.value
            if case .failure(let error as UnifiedSyncSchedulerError) = res,
               case .sessionCancelled(let reason, let ep) = error {
                XCTAssertEqual(reason, "ws_4003_unauthorized")
                XCTAssertEqual(ep, epochA)
                cancelledCount += 1
            } else {
                XCTFail("Expected sessionCancelled for Account A job, got \(res)")
            }
        }
        XCTAssertEqual(cancelledCount, 50, "100% of 50 stale-session jobs must be cancelled")
        XCTAssertEqual(crossAccountWrites.value, 0, "Zero cross-account DB writes allowed")

        // Verify Account B starts cleanly under epochB.
        let bOutcome = try await scheduler.schedule(
            SyncJobRequest(syncKind: .globalSync, trigger: .coldLogin, scopes: ["team:proj:acctB"])
        ) { ctx in
            XCTAssertEqual(ctx.sessionEpoch, epochB)
            accountBWrites.withValue { $0 += 1 }
            return SyncExecutionResult(returnedEvents: 2, httpStatus: 200)
        }
        XCTAssertEqual(bOutcome.sessionEpoch, epochB)
        XCTAssertEqual(accountBWrites.value, 1)
        XCTAssertEqual(crossAccountWrites.value, 0)
    }

    // MARK: - Matrix 5: Anti-Starvation Fairness, Dirty Follow-Up, Pagination, Retry + 429 Circuit Breaker

    func testMatrix5AntiStarvationFairnessByCountK5AndWaitTime10s() async throws {
        // Part A: Count-based fairness (K = 5 consecutive high-priority dispatches -> 6th grants P2/P3).
        let clock = AtomicFakeClock(initialMs: 1_000)
        let scheduler = UnifiedSyncScheduler(
            config: UnifiedSyncSchedulerConfig(
                maxTotalSlots: 2,
                reservedForegroundSlots: 1,
                fairnessHighPriorityStreakLimit: 5,
                starvationThresholdMs: 10_000
            ),
            clockMs: { clock.nowMs() },
            wallClockSeconds: { clock.wallSeconds() },
            jitterMs: { _ in 0 }
        )

        let gate0 = AsyncGate()
        let gate1 = AsyncGate()
        let dispatchOrder = ThreadSafeBox<[String]>([])

        // Occupy both slots initially with 2 P1 jobs (streak = 2).
        let init0 = Task {
            try await scheduler.schedule(
                SyncJobRequest(syncKind: .globalSync, trigger: .channelOpen, priority: .p1High, scopes: ["hp-0"])
            ) { _ in
                dispatchOrder.withValue { $0.append("hp-0") }
                await gate0.wait()
                return SyncExecutionResult(returnedEvents: 0, httpStatus: 200)
            }
        }
        let init1 = Task {
            try await scheduler.schedule(
                SyncJobRequest(syncKind: .globalSync, trigger: .channelOpen, priority: .p1High, scopes: ["hp-1"])
            ) { _ in
                dispatchOrder.withValue { $0.append("hp-1") }
                await gate1.wait()
                return SyncExecutionResult(returnedEvents: 0, httpStatus: 200)
            }
        }
        for _ in 0..<40 {
            if await scheduler.snapshot().activeTotalCount == 2 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        // Queue 1 P3 job AND 5 more competing P1 jobs.
        let p3Task = Task {
            try await scheduler.schedule(
                SyncJobRequest(syncKind: .e2eeScopeSync, trigger: .coldLogin, priority: .p3Low, scopes: ["bg-starving"], batchable: false)
            ) { _ in
                dispatchOrder.withValue { $0.append("bg-starving") }
                return SyncExecutionResult(returnedEvents: 1, httpStatus: 200)
            }
        }
        var moreHpTasks: [Task<SyncJobOutcome, Error>] = []
        for idx in 2..<7 {
            moreHpTasks.append(Task {
                try await scheduler.schedule(
                    SyncJobRequest(syncKind: .globalSync, trigger: .channelOpen, priority: .p1High, scopes: ["hp-\(idx)"])
                ) { _ in
                    dispatchOrder.withValue { $0.append("hp-\(idx)") }
                    return SyncExecutionResult(returnedEvents: 0, httpStatus: 200)
                }
            })
        }
        for _ in 0..<40 {
            if await scheduler.snapshot().pendingCount == 6 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        // Release both initial slots so dispatches 3, 4, 5 run P1 (streak reaches K=5),
        // then dispatch 6 MUST grant fairness slot to `bg-starving` BEFORE hp-5 / hp-6!
        await gate0.open()
        await gate1.open()
        _ = try await init0.value
        _ = try await init1.value
        _ = try await p3Task.value
        for t in moreHpTasks { _ = try await t.value }

        let order = dispatchOrder.value
        let bgPos = try XCTUnwrap(order.firstIndex(of: "bg-starving"))
        XCTAssertLessThanOrEqual(bgPos, 5, "Fairness must grant P2/P3 a slot after K=5 high-priority dispatches (order=\(order))")
        let fairnessSnap = await scheduler.snapshot()
        XCTAssertGreaterThanOrEqual(fairnessSnap.totalFairnessGrants, 1)

        // Part B: Time-based fairness (>= 10_000ms wait preempts competing P1 even with streak < K).
        let clockB = AtomicFakeClock(initialMs: 50_000)
        let schedulerB = UnifiedSyncScheduler(
            config: UnifiedSyncSchedulerConfig(
                maxTotalSlots: 2,
                reservedForegroundSlots: 1,
                fairnessHighPriorityStreakLimit: 5,
                starvationThresholdMs: 10_000
            ),
            clockMs: { clockB.nowMs() },
            wallClockSeconds: { clockB.wallSeconds() },
            jitterMs: { _ in 0 }
        )
        let holdA = AsyncGate()
        let holdB = AsyncGate()
        let orderB = ThreadSafeBox<[String]>([])

        let b0 = Task {
            try await schedulerB.schedule(
                SyncJobRequest(syncKind: .globalSync, trigger: .channelOpen, priority: .p1High, scopes: ["b-hp-0"])
            ) { _ in
                orderB.withValue { $0.append("b-hp-0") }
                await holdA.wait()
                return SyncExecutionResult()
            }
        }
        let b1 = Task {
            try await schedulerB.schedule(
                SyncJobRequest(syncKind: .globalSync, trigger: .channelOpen, priority: .p1High, scopes: ["b-hp-1"])
            ) { _ in
                orderB.withValue { $0.append("b-hp-1") }
                await holdB.wait()
                return SyncExecutionResult()
            }
        }
        for _ in 0..<40 {
            if await schedulerB.snapshot().activeTotalCount == 2 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        // Enqueue P2 job at t=50_000ms, then advance fake clock by 10_000ms and enqueue a competing P1!
        let p2Waiting = Task {
            try await schedulerB.schedule(
                SyncJobRequest(syncKind: .globalSync, trigger: .manualRefresh, priority: .p2Normal, scopes: ["p2-aged"])
            ) { _ in
                orderB.withValue { $0.append("p2-aged") }
                return SyncExecutionResult()
            }
        }
        for _ in 0..<40 {
            if await schedulerB.snapshot().pendingCount == 1 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        clockB.advance(byMs: 10_000)
        let lateP1 = Task {
            try await schedulerB.schedule(
                SyncJobRequest(syncKind: .globalSync, trigger: .channelOpen, priority: .p1High, scopes: ["b-hp-late"])
            ) { _ in
                orderB.withValue { $0.append("b-hp-late") }
                return SyncExecutionResult()
            }
        }
        for _ in 0..<40 {
            if await schedulerB.snapshot().pendingCount == 2 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        await holdA.open()
        await holdB.open()
        _ = try await (b0.value, b1.value, p2Waiting.value, lateP1.value)

        let p2Idx = try XCTUnwrap(orderB.value.firstIndex(of: "p2-aged"))
        let lateP1Idx = try XCTUnwrap(orderB.value.firstIndex(of: "b-hp-late"))
        XCTAssertLessThan(p2Idx, lateP1Idx, "P2 waiting >= 10s must win fairness turn ahead of newly queued P1")
    }

    func testMatrix5DirtyFollowUpAndPaginationResubmissionWithP0Preemption() async throws {
        // Part A: Rule 3 — 5 mid-flight triggers mark dirty = true and coalesce into EXACTLY 1 follow-up run!
        let scheduler = UnifiedSyncScheduler(
            config: UnifiedSyncSchedulerConfig(maxTotalSlots: 2, reservedForegroundSlots: 1)
        )
        let firstStarted = AsyncGate()
        let firstRelease = AsyncGate()
        let executions = ThreadSafeBox<[Bool]>([])

        let primary = Task {
            try await scheduler.schedule(
                SyncJobRequest(
                    syncKind: .e2eeScopeSync,
                    trigger: .channelGap,
                    scopes: ["team:proj:dirty-room"],
                    cursorKey: "c1",
                    batchable: false,
                    generationTag: "gen-1"
                )
            ) { ctx in
                let idx = executions.withValue { arr -> Int in
                    arr.append(ctx.isFollowUp)
                    return arr.count
                }
                if idx == 1 {
                    await firstStarted.open()
                    await firstRelease.wait()
                }
                return SyncExecutionResult(returnedEvents: idx, httpStatus: 200)
            }
        }
        await firstStarted.wait()

        // 5 new triggers arrive mid-flight with newer generationTag / forceFollowUpIfInFlight -> merge into 1 follow-up!
        let followUpTasks = (0..<5).map { idx in
            Task {
                try await scheduler.schedule(
                    SyncJobRequest(
                        syncKind: .e2eeScopeSync,
                        trigger: .channelGap,
                        scopes: ["team:proj:dirty-room"],
                        cursorKey: "c2",
                        batchable: false,
                        generationTag: "gen-2",
                        forceFollowUpIfInFlight: idx == 0
                    )
                ) { ctx in
                    executions.withValue { $0.append(ctx.isFollowUp) }
                    return SyncExecutionResult(returnedEvents: 9, httpStatus: 200)
                }
            }
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        await firstRelease.open()

        let primaryOut = try await primary.value
        XCTAssertEqual(primaryOut.returnedEvents, 1)
        for t in followUpTasks {
            let out = try await t.value
            XCTAssertEqual(out.returnedEvents, 9)
        }
        XCTAssertEqual(executions.value, [false, true], "Mid-flight triggers must produce strictly 1 follow-up execution")

        // Part B: Rule 4 — Pagination (`has_more == true`) re-submits next page through scheduler & allows P0 preemption!
        let page1Started = AsyncGate()
        let page1Release = AsyncGate()
        let trace = ThreadSafeBox<[String]>([])

        let pagedTask = Task {
            try await scheduler.schedule(
                SyncJobRequest(
                    syncKind: .e2eeScopeSync,
                    trigger: .coldLogin,
                    priority: .p3Low,
                    scopes: ["team:proj:paged"],
                    cursorKey: "p1",
                    batchable: false
                )
            ) { ctx in
                trace.withValue { $0.append("page:\(ctx.cursorKey)") }
                if ctx.cursorKey == "p1" {
                    await page1Started.open()
                    await page1Release.wait()
                    return SyncExecutionResult(returnedEvents: 10, httpStatus: 200, hasMore: true, nextCursorKey: "p2")
                } else if ctx.cursorKey == "p2" {
                    return SyncExecutionResult(returnedEvents: 5, httpStatus: 200, hasMore: true, nextCursorKey: "p3")
                } else {
                    return SyncExecutionResult(returnedEvents: 2, httpStatus: 200, hasMore: false)
                }
            }
        }
        await page1Started.wait()

        // While Page 1 holds the background slot, a P0 job runs immediately on the Reserved Foreground Slot!
        let p0Outcome = try await scheduler.schedule(
            SyncJobRequest(
                syncKind: .channelSync,
                trigger: .sendBlocked,
                priority: .p0Critical,
                scopes: ["team:proj:urgent"],
                isForeground: true
            )
        ) { _ in
            trace.withValue { $0.append("p0-urgent") }
            return SyncExecutionResult(returnedEvents: 1, httpStatus: 200)
        }
        XCTAssertEqual(p0Outcome.returnedEvents, 1)
        await page1Release.open()

        let pagedOutcome = try await pagedTask.value
        XCTAssertEqual(pagedOutcome.pagesExecuted, 3)
        XCTAssertEqual(pagedOutcome.returnedEvents, 17)
        XCTAssertEqual(trace.value, ["page:p1", "p0-urgent", "page:p2", "page:p3"])
        let paginationSnap = await scheduler.snapshot()
        XCTAssertEqual(paginationSnap.totalPaginationResubmissions, 2)
    }

    func testMatrix5RetryBackoffInjectableJitterAndShared429CircuitBreakerPausesP4() async throws {
        // Verify Retry-After parsing (seconds + floor >= 1000ms + RFC 7231 HTTP-date).
        XCTAssertEqual(UnifiedSyncScheduler.parseRetryAfterMs("0", nowEpochSeconds: 1_000), 1_000)
        XCTAssertEqual(UnifiedSyncScheduler.parseRetryAfterMs("3", nowEpochSeconds: 1_000), 3_000)
        XCTAssertEqual(
            UnifiedSyncScheduler.parseRetryAfterMs("Thu, 01 Jan 1970 00:16:45 GMT", nowEpochSeconds: 1_000),
            5_000
        )

        let clock = AtomicFakeClock(initialMs: 10_000)
        let recordedSleeps = ThreadSafeBox<[Int64]>([])
        let scheduler = UnifiedSyncScheduler(
            config: UnifiedSyncSchedulerConfig(
                maxTotalSlots: 4,
                reservedForegroundSlots: 2,
                baseBackoffMs: 1_000,
                maxBackoffMs: 30_000,
                maxRetries: 3,
                minRetryAfterMs: 1_000
            ),
            clockMs: { clock.nowMs() },
            wallClockSeconds: { clock.wallSeconds() },
            sleepMs: { ms in
                recordedSleeps.withValue { $0.append(ms) }
                // Advance fake clock deterministically without waiting real wall seconds!
                try await Task.sleep(nanoseconds: 5_000_000)
                clock.advance(byMs: ms)
            },
            jitterMs: { base in base / 10 } // Deterministic +10% jitter!
        )

        let attempts = ThreadSafeBox(0)
        let p4ExecutedWhileBreakerOpen = ThreadSafeBox(false)
        let p4Completed = ThreadSafeBox(false)

        // Attempt 0 throws HTTP 429 (`Retry-After: 0` -> floored to 1000ms), Attempt 1 throws 503, Attempt 2 succeeds!
        let retryTask = Task {
            try await scheduler.schedule(
                SyncJobRequest(
                    syncKind: .e2eeScopeSync,
                    trigger: .channelGap,
                    priority: .p2Normal,
                    scopes: ["team:proj:rate-limited"],
                    batchable: false
                )
            ) { ctx in
                let current = attempts.withValue { a -> Int in
                    a += 1
                    return a
                }
                if current == 1 {
                    throw UnifiedSyncRetryableError(statusCode: 429, retryAfterHeader: "0", message: "rate_limited")
                } else if current == 2 {
                    throw UnifiedSyncRetryableError(statusCode: 503, message: "service_unavailable")
                }
                XCTAssertEqual(ctx.attempt, 2)
                return SyncExecutionResult(returnedEvents: 4, httpStatus: 200)
            }
        }

        // Wait briefly for 429 to trip the shared circuit breaker, then submit a P4 job.
        for _ in 0..<20 {
            if await scheduler.snapshot().totalCircuitBreakerTrips >= 1 { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let p4Task = Task {
            try await scheduler.schedule(
                SyncJobRequest(
                    syncKind: .globalSync,
                    trigger: .periodicPoll,
                    priority: .p4Maintenance,
                    scopes: ["team:proj:p4-cb"]
                )
            ) { _ in
                if await scheduler.isCircuitBreakerOpen() {
                    p4ExecutedWhileBreakerOpen.withValue { $0 = true }
                }
                p4Completed.withValue { $0 = true }
                return SyncExecutionResult(returnedEvents: 0, httpStatus: 200)
            }
        }

        let outcome = try await retryTask.value
        _ = try await p4Task.value

        XCTAssertEqual(attempts.value, 3)
        XCTAssertEqual(outcome.retryCount, 2)
        XCTAssertEqual(outcome.returnedEvents, 4)
        XCTAssertFalse(p4ExecutedWhileBreakerOpen.value, "P4 must remain paused while 429 circuit breaker is open")
        XCTAssertTrue(p4Completed.value, "P4 must resume once circuit breaker cooldown elapses")
        // Verify deterministic backoff + jitter delays (>= 1000ms floor on 429, then 2000 + 200 = 2200ms on attempt 2).
        XCTAssertTrue(recordedSleeps.value.contains { $0 >= 1_000 })
        XCTAssertTrue(recordedSleeps.value.contains(2_200), "Expected 2000ms + 10% jitter (2200ms), got \(recordedSleeps.value)")
        let cbSnap = await scheduler.snapshot()
        XCTAssertGreaterThanOrEqual(cbSnap.totalCircuitBreakerTrips, 1)
    }

    // MARK: - Matrix 6: #12-audit All 5 Race Scenarios (0 Events Lost)

    func testMatrix6AuditScenario5CrossPlatformPolicyAndSafeCursorInvariants() throws {
        let validCursor = ExternalJoinAcceptanceCursorPayload(
            createdAt: "2026-12-30T10:05:00.500000Z",
            eventId: "11111111-1111-4111-8111-111111111111",
            ordering: ExternalJoinAcceptanceCursorPayload.canonicalOrdering,
            visibilityModel: "eventual_outbox",
            recommendedOverlapMs: 2_000
        )

        // 1. Eligible background bulk join with continuous WS & valid server acceptance_cursor -> SKIP + needs_catchup = true.
        let eligible = PostJoinSyncAuditPolicy.evaluateSkipBackgroundPostJoinSync(
            PostJoinSyncEligibilityInput(
                cid: "team:proj:bg",
                isBulkBackgroundJoin: true,
                isForeground: false,
                isHistorical: false,
                isRetiredAdmittedRejoin: false,
                isWebSocketConnectedAtJoinStart: true,
                isWebSocketConnectedAtJoinComplete: true,
                webSocketDisconnectedDuringJoin: false,
                acceptanceCursor: validCursor
            )
        )
        XCTAssertTrue(eligible.shouldSkipImmediateSync)
        XCTAssertTrue(eligible.needsCatchup)
        XCTAssertEqual(eligible.reason, .eligibleBackgroundSkip)

        // 2. Foreground -> FORBID skip, recommend P1.
        let fg = PostJoinSyncAuditPolicy.evaluateSkipBackgroundPostJoinSync(
            PostJoinSyncEligibilityInput(
                cid: "team:proj:fg",
                isBulkBackgroundJoin: true,
                isForeground: true,
                isHistorical: false,
                isRetiredAdmittedRejoin: false,
                isWebSocketConnectedAtJoinStart: true,
                isWebSocketConnectedAtJoinComplete: true,
                webSocketDisconnectedDuringJoin: false,
                acceptanceCursor: validCursor
            )
        )
        XCTAssertFalse(fg.shouldSkipImmediateSync)
        XCTAssertEqual(fg.reason, .foregroundChannel)
        XCTAssertEqual(fg.recommendedPriority, .p1High)

        // 3. WS disconnected at start / mid-bulk / complete -> FORBID skip + needs_catchup = true.
        for (start, complete, mid, expectedReason) in [
            (false, true, false, PostJoinSyncDecisionReason.webSocketDisconnectedAtStart),
            (true, false, false, PostJoinSyncDecisionReason.webSocketDisconnectedAtComplete),
            (true, true, true, PostJoinSyncDecisionReason.webSocketDisconnectedDuringJoin)
        ] {
            let wsDecision = PostJoinSyncAuditPolicy.evaluateSkipBackgroundPostJoinSync(
                PostJoinSyncEligibilityInput(
                    cid: "team:proj:ws",
                    isBulkBackgroundJoin: true,
                    isForeground: false,
                    isHistorical: false,
                    isRetiredAdmittedRejoin: false,
                    isWebSocketConnectedAtJoinStart: start,
                    isWebSocketConnectedAtJoinComplete: complete,
                    webSocketDisconnectedDuringJoin: mid,
                    acceptanceCursor: validCursor
                )
            )
            XCTAssertFalse(wsDecision.shouldSkipImmediateSync)
            XCTAssertTrue(wsDecision.needsCatchup)
            XCTAssertEqual(wsDecision.reason, expectedReason)
        }

        // 4. Historical, retired-admitted rejoin, non-bulk, or missing acceptance_cursor -> FORBID skip.
        XCTAssertEqual(
            PostJoinSyncAuditPolicy.evaluateSkipBackgroundPostJoinSync(
                PostJoinSyncEligibilityInput(
                    cid: "c", isBulkBackgroundJoin: true, isForeground: false, isHistorical: true,
                    isRetiredAdmittedRejoin: false, isWebSocketConnectedAtJoinStart: true,
                    isWebSocketConnectedAtJoinComplete: true, webSocketDisconnectedDuringJoin: false,
                    acceptanceCursor: validCursor
                )
            ).reason,
            .historicalRecovery
        )
        XCTAssertEqual(
            PostJoinSyncAuditPolicy.evaluateSkipBackgroundPostJoinSync(
                PostJoinSyncEligibilityInput(
                    cid: "c", isBulkBackgroundJoin: true, isForeground: false, isHistorical: false,
                    isRetiredAdmittedRejoin: true, isWebSocketConnectedAtJoinStart: true,
                    isWebSocketConnectedAtJoinComplete: true, webSocketDisconnectedDuringJoin: false,
                    acceptanceCursor: validCursor
                )
            ).reason,
            .retiredAdmittedRejoin
        )
        XCTAssertEqual(
            PostJoinSyncAuditPolicy.evaluateSkipBackgroundPostJoinSync(
                PostJoinSyncEligibilityInput(
                    cid: "c", isBulkBackgroundJoin: false, isForeground: false, isHistorical: false,
                    isRetiredAdmittedRejoin: false, isWebSocketConnectedAtJoinStart: true,
                    isWebSocketConnectedAtJoinComplete: true, webSocketDisconnectedDuringJoin: false,
                    acceptanceCursor: validCursor
                )
            ).reason,
            .notBulkBackground
        )
        XCTAssertEqual(
            PostJoinSyncAuditPolicy.evaluateSkipBackgroundPostJoinSync(
                PostJoinSyncEligibilityInput(
                    cid: "c", isBulkBackgroundJoin: true, isForeground: false, isHistorical: false,
                    isRetiredAdmittedRejoin: false, isWebSocketConnectedAtJoinStart: true,
                    isWebSocketConnectedAtJoinComplete: true, webSocketDisconnectedDuringJoin: false,
                    acceptanceCursor: nil
                )
            ).reason,
            .missingOrInvalidAcceptanceCursor
        )

        // 5. computeSafePostJoinCursor invariants:
        let oldMembership = ScopeSyncCursorPayload(
            createdAt: "2026-12-30T10:00:00.000000Z",
            eventId: ExternalJoinAcceptanceCursorPayload.zeroEventId
        )
        // Normal member: acceptance_cursor - 2000ms = 10:04:58.500000Z.
        let normalSafe = PostJoinSyncAuditPolicy.computeSafePostJoinCursor(
            acceptanceCursor: validCursor,
            membershipCursor: oldMembership
        )
        XCTAssertEqual(normalSafe?.createdAt, "2026-12-30T10:04:58.500000Z")
        XCTAssertEqual(normalSafe?.eventId, ExternalJoinAcceptanceCursorPayload.zeroEventId)

        // Recent re-invite (membership newer than overlap): clamp UP to membership entitlement floor!
        let recentReinviteMembership = ScopeSyncCursorPayload(
            createdAt: "2026-12-30T10:04:59.750000Z",
            eventId: ExternalJoinAcceptanceCursorPayload.zeroEventId
        )
        let clampedSafe = PostJoinSyncAuditPolicy.computeSafePostJoinCursor(
            acceptanceCursor: validCursor,
            membershipCursor: recentReinviteMembership
        )
        XCTAssertEqual(clampedSafe, recentReinviteMembership, "Never rewind before re-invite membership floor")

        // Preserve earlier in-membership saved cursor so unread events are never skipped!
        let earlierSaved = ScopeSyncCursorPayload(
            createdAt: "2026-12-30T10:02:00.000000Z",
            eventId: "22222222-2222-4222-8222-222222222222"
        )
        let preserved = PostJoinSyncAuditPolicy.computeSafePostJoinCursor(
            acceptanceCursor: validCursor,
            membershipCursor: oldMembership,
            existingSavedCursor: earlierSaved
        )
        XCTAssertEqual(preserved, earlierSaved)

        // Outbox delay > 2s hint rewinds past 2s window while staying >= membership_cursor!
        let lagRewind = PostJoinSyncAuditPolicy.computeSafePostJoinCursor(
            acceptanceCursor: validCursor,
            membershipCursor: oldMembership,
            outboxLagHint: OutboxLagHint(serverMlsEpoch: 5, localMlsEpoch: 4, expandedOverlapMs: 15_000)
        )
        XCTAssertEqual(lagRewind, oldMembership)
    }

    func testMatrix6AuditScenarios1To4LiveE2eRepositoryZeroLostEvents() throws {
        let host = "b07-audit-\(UUID().uuidString.lowercased()).invalid"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("b07-audit-\(UUID().uuidString)")
        let suite = "b07-audit-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            B07FixtureURLProtocol.unregister(host: host)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: MockSecureStore())
        let mlsClient = MlsClient(
            storageFolderURL: root,
            deviceIdStore: deviceStore,
            userDefaults: defaults,
            importLegacyStorage: false
        )
        try mlsClient.setup(with: "bob")

        let cid = try ChannelId(cid: "team:proj:b07-audit-room")
        let database = makeInMemoryDatabase()
        let bobAccount = try JSONDecoder.ermis.decode(
            CurrentUserPayload.self,
            from: Data(#"{"id":"bob","name":"Bob"}"#.utf8)
        )
        let baseSeconds = Int64(Date().timeIntervalSince1970)
        let memberCreatedAt = Date(timeIntervalSince1970: TimeInterval(baseSeconds - 300))
        let acceptanceTs = try XCTUnwrap(ScopeSyncCursorPayload.formatRFC3339Micros(totalMicros: baseSeconds * 1_000_000))
        let s1Ts = try XCTUnwrap(ScopeSyncCursorPayload.formatRFC3339Micros(totalMicros: baseSeconds * 1_000_000 + 100_000))
        let commitTs = try XCTUnwrap(ScopeSyncCursorPayload.formatRFC3339Micros(totalMicros: (baseSeconds + 1) * 1_000_000))
        let s3Ts = try XCTUnwrap(ScopeSyncCursorPayload.formatRFC3339Micros(totalMicros: (baseSeconds + 2) * 1_000_000))
        let s4Ts = try XCTUnwrap(ScopeSyncCursorPayload.formatRFC3339Micros(totalMicros: (baseSeconds - 5) * 1_000_000))
        try database.writeAndWait { session in
            try session.saveCurrentUser(payload: bobAccount, projectId: "proj")
            guard let ctx = session as? NSManagedObjectContext else { return }
            let channel = ChannelDTO.loadOrCreate(cid: cid, context: ctx, cache: nil)
            channel.mlsEnabled = true
            channel.mlsEpoch = 1
            let user = UserDTO.loadOrCreate(id: "bob", projectId: "proj", context: ctx, cache: nil)
            user.projectId = "proj"
            let member = MemberDTO.loadOrCreate(userId: "bob", channelId: cid, context: ctx, cache: nil)
            member.user = user
            member.channelRoleRaw = MemberRole.member.rawValue
            member.memberCreatedAt = memberCreatedAt.bridgeDate
            channel.membership = member
            channel.members.insert(member)
        }

        // Alice creates group & welcomes Bob at epoch N+1 (epoch 1).
        let aliceProvider = Provider()
        let aliceIdentity = try Identity(provider: aliceProvider, userId: "alice")
        let aliceGroup = try Group.createWithCid(provider: aliceProvider, founder: aliceIdentity, cid: cid.rawValue)
        let bobProvider = try XCTUnwrap(mlsClient.provider)
        let bobIdentity = try XCTUnwrap(mlsClient.identity)
        let bobKp = try bobIdentity.keyPackage(provider: bobProvider)
        let addBobBundle = try aliceGroup.addMembers(provider: aliceProvider, sender: aliceIdentity, newMembers: [bobKp])
        try aliceGroup.mergePendingCommit(provider: aliceProvider)
        try aliceGroup.saveState(provider: aliceProvider)
        let bobTree = aliceGroup.exportRatchetTree()
        let bobGroup = try Group.joinWithWelcome(
            provider: bobProvider,
            welcome: try XCTUnwrap(addBobBundle.welcome),
            ratchetTree: bobTree
        )
        try bobGroup.saveState(provider: bobProvider)
        let localEpochN1 = bobGroup.epoch() // epoch 1

        // Scenario 1 message: sent right after join before WS subscribe!
        let s1MsgId = UUID().uuidString.lowercased()
        let s1Secret = "SCENARIO_1_GAP_MESSAGE_CAPTURED"
        let s1Cipher = try aliceGroup.createMessage(
            provider: aliceProvider,
            sender: aliceIdentity,
            plaintext: try JSONEncoder().encode(E2ePayload(text: s1Secret, attachments: [], stickerUrl: nil))
        )
        try aliceGroup.saveState(provider: aliceProvider)

        // Scenario 3: Alice performs a concurrent commit to epoch N+2 (adds Charlie) and encrypts an N+2 message!
        let charlieProvider = Provider()
        let charlieIdentity = try Identity(provider: charlieProvider, userId: "charlie")
        let charlieKp = try charlieIdentity.keyPackage(provider: charlieProvider)
        let commitN2Bundle = try aliceGroup.addMembers(provider: aliceProvider, sender: aliceIdentity, newMembers: [charlieKp])
        try aliceGroup.mergePendingCommit(provider: aliceProvider)
        try aliceGroup.saveState(provider: aliceProvider)
        let epochN2 = aliceGroup.epoch() // epoch 2
        XCTAssertEqual(epochN2, localEpochN1 + 1)

        let s3MsgId = UUID().uuidString.lowercased()
        let s3Secret = "SCENARIO_3_EPOCH_N2_DECRYPTED"
        let s3Cipher = try aliceGroup.createMessage(
            provider: aliceProvider,
            sender: aliceIdentity,
            plaintext: try JSONEncoder().encode(E2ePayload(text: s3Secret, attachments: [], stickerUrl: nil))
        )
        try aliceGroup.saveState(provider: aliceProvider)

        // Scenario 4: Outbox-delayed message (timestamp 5s before acceptance_cursor, outside 2s window!).
        let s4MsgId = UUID().uuidString.lowercased()
        let s4Secret = "SCENARIO_4_OUTBOX_LAG_RECOVERED"
        let s4Cipher = try aliceGroup.createMessage(
            provider: aliceProvider,
            sender: aliceIdentity,
            plaintext: try JSONEncoder().encode(E2ePayload(text: s4Secret, attachments: [], stickerUrl: nil))
        )
        try aliceGroup.saveState(provider: aliceProvider)

        let serverLock = NSLock()
        var syncRequestsCount = 0
        var requestedCursors: [String] = []
        var serverEvents: [[String: Any]] = [
            [
                "event_id": UUID().uuidString.lowercased(),
                "type": "application",
                "created_at": s1Ts,
                "data": [
                    "id": s1MsgId,
                    "cid": cid.rawValue,
                    "type": "regular",
                    "content_type": "mls",
                    "mls_ciphertext": Data(s1Cipher).base64EncodedString(),
                    "mls_epoch": Int(localEpochN1),
                    "group_generation": 0,
                    "created_at": s1Ts,
                    "user": ["id": "alice", "name": "Alice", "project_id": "proj"]
                ]
            ]
        ]

        B07FixtureURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/generation") {
                let genJSON = """
                {
                  "group_generation": 0,
                  "current_epoch": \(localEpochN1),
                  "membership_version": "fixture",
                  "state": "activated",
                  "reason": "delivery_pending",
                  "retryable": false,
                  "incident_id": null,
                  "recovery_action": "none",
                  "recovery_revision": "1",
                  "repair_retry_until": null,
                  "capability": {
                    "protocol_version": 1,
                    "automatic_enabled": false,
                    "repair_timeout_seconds": 900,
                    "max_group_info_bytes": 1048576,
                    "max_ratchet_tree_bytes": 1048576,
                    "max_welcome_recipients": 200,
                    "max_welcome_bytes": 6291456
                  }
                }
                """
                return (200, [:], Data(genJSON.utf8))
            }
            guard path == "/sync" else { return (200, [:], Data("{}".utf8)) }
            var reqCursor = ""
            if let body = request.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let cursors = obj["cursors"] as? [String: [String: Any]],
               let c = cursors[cid.rawValue]?["created_at"] as? String {
                reqCursor = c
            }
            serverLock.lock()
            syncRequestsCount += 1
            requestedCursors.append(reqCursor)
            // Filter events >= requested cursor (simulating real server cursor filtering!)
            let filtered = serverEvents.filter { ev in
                let ts = (ev["created_at"] as? String) ?? ""
                return reqCursor.isEmpty || ts >= reqCursor
            }
            serverLock.unlock()
            let nextCursor: Any = filtered.last.map {
                ["created_at": $0["created_at"] as? String ?? "", "event_id": $0["event_id"] as? String ?? ""]
            } ?? NSNull()
            let respObj: [String: Any] = [
                "channels": [
                    cid.rawValue: [
                        "events": filtered,
                        "has_more": false,
                        "next_cursor": nextCursor
                    ]
                ]
            ]
            return (200, [:], try JSONSerialization.data(withJSONObject: respObj))
        }

        let api = try makeFixtureAPIClient(host: host)
        let eventsCenter = EventNotificationCenter(database: database)
        let e2e = E2eRepository(
            database: database,
            eventNotificationCenter: eventsCenter,
            mlsClient: mlsClient,
            apiClient: api
        )

        // --- Scenario 1: Background skip -> needs_catchup = true -> Foreground open forces P1 catch-up -> decrypts s1! ---
        e2e.setWebSocketConnectedForAudit(true)
        let acceptanceCursor = ExternalJoinAcceptanceCursorPayload(
            createdAt: acceptanceTs,
            eventId: UUID().uuidString.lowercased(),
            ordering: ExternalJoinAcceptanceCursorPayload.canonicalOrdering,
            recommendedOverlapMs: 2_000
        )
        let s1Decision = e2e.schedulePostExternalJoinSync(
            cid: cid,
            isForeground: false,
            isBulkBackgroundJoin: true,
            isHistorical: false,
            isRetiredAdmittedRejoin: false,
            wsConnectedAtStart: true,
            wsDisconnectGenAtStart: e2e.currentWsDisconnectGeneration(),
            acceptanceCursor: acceptanceCursor
        )
        XCTAssertTrue(s1Decision.shouldSkipImmediateSync)
        XCTAssertTrue(e2e.isScopeMarkedNeedsCatchup(cid.rawValue))
        serverLock.lock()
        let countAfterSkip = syncRequestsCount
        serverLock.unlock()
        XCTAssertEqual(countAfterSkip, 0, "Eligible background skip must not fire immediate post-join sync")

        // User opens channel in foreground -> ensureE2eeReady detects needs_catchup == true -> forces P1 catch-up!
        let readyExp = expectation(description: "s1_foreground_open")
        e2e.ensureE2eeReady(for: cid) { _ in readyExp.fulfill() }
        wait(for: [readyExp], timeout: 5)

        let s1DecryptedExp = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                var text: String?
                database.viewContext.performAndWait {
                    text = MessageDecryptDTO.load(messageId: s1MsgId, context: database.viewContext)?.text
                }
                return text == s1Secret && !e2e.isScopeMarkedNeedsCatchup(cid.rawValue)
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [s1DecryptedExp], timeout: 8), .completed)

        // --- Scenario 2: WS disconnect mid-bulk background join -> FORBID skip & mark needs_catchup = true! ---
        let tracking = e2e.beginBulkBackgroundJoinTracking(for: cid)
        XCTAssertTrue(tracking.wsConnectedAtStart)
        // WS drops mid-bulk join and reconnects before join completes!
        e2e.setWebSocketConnectedForAudit(false)
        XCTAssertTrue(e2e.isScopeMarkedNeedsCatchup(cid.rawValue))
        e2e.setWebSocketConnectedForAudit(true)
        e2e.endBulkBackgroundJoinTracking(for: cid)

        let s2Done = expectation(description: "s2_forced_catchup")
        let s2Decision = e2e.schedulePostExternalJoinSync(
            cid: cid,
            isForeground: false,
            isBulkBackgroundJoin: true,
            isHistorical: false,
            isRetiredAdmittedRejoin: false,
            wsConnectedAtStart: tracking.wsConnectedAtStart,
            wsDisconnectGenAtStart: tracking.wsDisconnectGenAtStart,
            acceptanceCursor: acceptanceCursor
        ) {
            s2Done.fulfill()
        }
        XCTAssertFalse(s2Decision.shouldSkipImmediateSync, "WS disconnect mid-bulk MUST forbid skipping post-join sync")
        XCTAssertEqual(s2Decision.reason, .webSocketDisconnectedDuringJoin)
        wait(for: [s2Done], timeout: 8)

        // --- Scenario 3: Concurrent commit (epoch N+2 arrives on WS while local at N+1) -> schedules sync -> decrypts N+2! ---
        let commitEventId = UUID().uuidString.lowercased()
        let s3EventId = UUID().uuidString.lowercased()
        serverLock.lock()
        serverEvents.append([
            "event_id": commitEventId,
            "type": "protocol",
            "created_at": commitTs,
            "data": [
                "type": "commit",
                "cid": cid.rawValue,
                "epoch": Int(epochN2),
                "group_generation": 0,
                "commit": Data(commitN2Bundle.commit).base64EncodedString(),
                "created_at": commitTs,
                "user": ["id": "alice", "name": "Alice", "project_id": "proj"],
                "device_id": "alice-dev"
            ]
        ])
        serverEvents.append([
            "event_id": s3EventId,
            "type": "application",
            "created_at": s3Ts,
            "data": [
                "id": s3MsgId,
                "cid": cid.rawValue,
                "type": "regular",
                "content_type": "mls",
                "mls_ciphertext": Data(s3Cipher).base64EncodedString(),
                "mls_epoch": Int(epochN2),
                "group_generation": 0,
                "created_at": s3Ts,
                "user": ["id": "alice", "name": "Alice", "project_id": "proj"]
            ]
        ])
        serverLock.unlock()

        // Verify policy action explicitly for foreground (P1) vs background (P2).
        XCTAssertEqual(
            PostJoinSyncAuditPolicy.evaluateConcurrentEpochJump(localEpoch: localEpochN1, incomingEpoch: epochN2, isForeground: true),
            .scheduleSyncBeforeDecrypt(priority: .p1High)
        )
        XCTAssertEqual(
            PostJoinSyncAuditPolicy.evaluateConcurrentEpochJump(localEpoch: localEpochN1, incomingEpoch: epochN2, isForeground: false),
            .scheduleSyncBeforeDecrypt(priority: .p2Normal)
        )

        // Deliver the epoch N+2 WS message row into DB and post MessageNewEvent while Bob is still at epoch N+1!
        let s3PayloadJSON: [String: Any] = [
            "id": s3MsgId,
            "cid": cid.rawValue,
            "type": "regular",
            "content_type": "mls",
            "mls_ciphertext": Data(s3Cipher).base64EncodedString(),
            "mls_epoch": Int(epochN2),
            "group_generation": 0,
            "created_at": s3Ts,
            "updated_at": s3Ts,
            "user": ["id": "alice", "name": "Alice", "project_id": "proj"]
        ]
        let s3Payload = try JSONDecoder.default.decode(
            MessagePayload.self,
            from: JSONSerialization.data(withJSONObject: s3PayloadJSON)
        )
        var s3MessageModel: ChatMessage!
        var channelModel: Channel!
        try database.writeAndWait { session in
            guard let channelDTO = session.channel(cid: cid) else {
                XCTFail("Expected seeded channel DTO")
                return
            }
            let dto = try session.saveMessage(
                payload: s3Payload,
                channelDTO: channelDTO,
                syncOwnReactions: false,
                cache: nil
            )
            s3MessageModel = try dto.asModel()
            channelModel = try channelDTO.asModel()
        }
        eventsCenter.process(
            MessageNewEvent(
                user: s3MessageModel.author,
                message: s3MessageModel,
                topicCids: [],
                channel: channelModel,
                createdAt: Date(),
                watcherCount: nil,
                unreadCount: nil,
                canonicalMessageSequence: nil
            )
        )

        let s3DecryptedExp = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                var text: String?
                database.viewContext.performAndWait {
                    text = MessageDecryptDTO.load(messageId: s3MsgId, context: database.viewContext)?.text
                }
                return text == s3Secret
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [s3DecryptedExp], timeout: 8), .completed)
        XCTAssertEqual(try mlsClient.loadGroup(with: cid.rawValue).epoch(), epochN2)

        // --- Scenario 4: Outbox delay > 2s (event created 5s before acceptance_cursor) recovered via metadata drift rewind! ---
        let s4EventId = UUID().uuidString.lowercased()
        let delayedTimestamp = s4Ts // 5s before acceptance_cursor -> missed by initial 2s overlap!
        serverLock.lock()
        serverEvents.append([
            "event_id": s4EventId,
            "type": "application",
            "created_at": delayedTimestamp,
            "data": [
                "id": s4MsgId,
                "cid": cid.rawValue,
                "type": "regular",
                "content_type": "mls",
                "mls_ciphertext": Data(s4Cipher).base64EncodedString(),
                "mls_epoch": Int(epochN2),
                "group_generation": 0,
                "created_at": delayedTimestamp,
                "user": ["id": "alice", "name": "Alice", "project_id": "proj"]
            ]
        ])
        serverLock.unlock()

        // Metadata cross-check sees server mlsEpoch ahead -> triggers safe rewind within membership bounds -> recovers s4!
        let s4Done = expectation(description: "s4_drift_catchup")
        let driftAction = e2e.reconcileChannelMetadataDrift(
            cid: cid,
            serverMlsEpoch: Int(epochN2) + 1,
            serverLastMessageAt: Date(timeIntervalSince1970: TimeInterval(baseSeconds - 5)),
            isForeground: true
        ) {
            s4Done.fulfill()
        }
        guard case .needsCatchup(let driftPriority, let rewindCursor) = driftAction else {
            XCTFail("Expected needsCatchup drift action, got \(driftAction)")
            return
        }
        XCTAssertEqual(driftPriority, .p1High)
        XCTAssertNotNil(rewindCursor)
        wait(for: [s4Done], timeout: 8)

        let s4DecryptedExp = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                var text: String?
                database.viewContext.performAndWait {
                    text = MessageDecryptDTO.load(messageId: s4MsgId, context: database.viewContext)?.text
                }
                return text == s4Secret
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [s4DecryptedExp], timeout: 8), .completed)
    }

    // MARK: - Matrix 7: Feature Flag Rollback (`false`) + CP05_5 14-Field Telemetry & 0% Duplicate HTTP Flights

    func testMatrix7FeatureFlagRollbackAndCP055ZeroUncoalescedDuplicateHttpFlights() async throws {
        // 1. Default config enables UnifiedSyncScheduler.
        let defaultConfig = ErmisClientConfig(
            apiKeyString: "b07-flag-key",
            endpointEnviroment: .init(baseURL: URL(string: "https://b07-flag.invalid")!),
            isErmis: false
        )
        XCTAssertTrue(defaultConfig.unifiedSyncSchedulerEnabled)

        // 2. Rollback (`unifiedSyncSchedulerEnabled = false`) cleanly bypasses UnifiedSyncScheduler!
        let host = "b07-flag-\(UUID().uuidString.lowercased()).invalid"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("b07-flag-\(UUID().uuidString)")
        let suite = "b07-flag-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            B07FixtureURLProtocol.unregister(host: host)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let telemetry = SyncStartupTelemetry()
        telemetry.beginStartupSession(mode: .reconnect)

        let syncHttpGate = DispatchSemaphore(value: 0)
        let syncHttpEntered = DispatchSemaphore(value: 0)
        let httpCounter = ThreadSafeBox(0)

        let cid = try ChannelId(cid: "team:proj:b07-flag-room")
        B07FixtureURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            if path == "/sync" {
                let n = httpCounter.withValue { c -> Int in c += 1; return c }
                if n == 1 {
                    syncHttpEntered.signal()
                    _ = syncHttpGate.wait(timeout: .now() + 5)
                }
                return (200, [:], Data(#"{"channels":{"\#(cid.rawValue)":{"events":[],"has_more":false}}}"#.utf8))
            }
            if path.hasSuffix("/sync") {
                return (200, [:], Data(#"{"events":[],"has_more":false}"#.utf8))
            }
            return (200, [:], Data("{}".utf8))
        }

        let api = try makeFixtureAPIClient(host: host, telemetry: telemetry)
        let database = makeInMemoryDatabase()
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: MockSecureStore())
        let mlsClient = MlsClient(
            storageFolderURL: root,
            deviceIdStore: deviceStore,
            userDefaults: defaults,
            importLegacyStorage: false
        )
        try mlsClient.setup(with: "bob")
        let bobAccount = try JSONDecoder.ermis.decode(
            CurrentUserPayload.self,
            from: Data(#"{"id":"bob","name":"Bob"}"#.utf8)
        )
        try database.writeAndWait { session in
            try session.saveCurrentUser(payload: bobAccount, projectId: "proj")
            guard let ctx = session as? NSManagedObjectContext else { return }
            let channel = ChannelDTO.loadOrCreate(cid: cid, context: ctx, cache: nil)
            channel.mlsEnabled = true
            channel.mlsGroupJoinedAt = Date(timeIntervalSince1970: 1_700_000_000).bridgeDate
            let user = UserDTO.loadOrCreate(id: "bob", projectId: "proj", context: ctx, cache: nil)
            user.projectId = "proj"
            let member = MemberDTO.loadOrCreate(userId: "bob", channelId: cid, context: ctx, cache: nil)
            member.user = user
            member.channelRoleRaw = MemberRole.member.rawValue
            member.memberCreatedAt = Date(timeIntervalSince1970: 1_700_000_000).bridgeDate
            channel.membership = member
            channel.members.insert(member)
        }

        let disabledScheduler = UnifiedSyncScheduler()
        var rollbackConfig = defaultConfig
        rollbackConfig.unifiedSyncSchedulerEnabled = false
        let syncRepoRollback = SyncRepository(
            config: rollbackConfig,
            offlineRequestsRepository: OfflineRequestsRepository(
                messageRepository: MessageRepository(
                    database: database,
                    apiClient: api,
                    e2eRepository: E2eRepository(
                        database: database,
                        eventNotificationCenter: EventNotificationCenter(database: database),
                        mlsClient: mlsClient,
                        apiClient: api,
                        unifiedSyncScheduler: disabledScheduler,
                        unifiedSyncSchedulerEnabled: false
                    )
                ),
                database: database,
                apiClient: api,
                maxHoursThreshold: 12
            ),
            database: database,
            apiClient: api,
            unifiedSyncScheduler: disabledScheduler
        )

        let rollbackRes = try await syncRepoRollback.coordinateChannelSync(cid: cid, cursorKey: "seq:1") { _ in
            SyncExecutionResult(returnedEvents: 2, httpStatus: 200)
        }
        XCTAssertEqual(rollbackRes.returnedEvents, 2)
        let disabledSnap = await disabledScheduler.snapshot()
        XCTAssertEqual(disabledSnap.totalDispatched, 0, "Disabled flag must bypass UnifiedSyncScheduler cleanly")

        // 3. With `unifiedSyncSchedulerEnabled = true`: overlapping websocket_reconnect + channel_open on POST /sync
        //    emits 0% uncoalesced concurrent duplicate HTTP flights while preserving exact 14-field CP05_5 telemetry!
        let enabledScheduler = UnifiedSyncScheduler(
            config: UnifiedSyncSchedulerConfig(reconnectDebounceMs: 0)
        )
        let e2eEnabled = E2eRepository(
            database: database,
            eventNotificationCenter: EventNotificationCenter(database: database),
            mlsClient: mlsClient,
            apiClient: api,
            unifiedSyncScheduler: enabledScheduler,
            unifiedSyncSchedulerEnabled: true
        )
        e2eEnabled.syncStartupTelemetry = telemetry

        let firstDone = expectation(description: "first_sync")
        let secondDone = expectation(description: "second_sync")
        e2eEnabled.performE2eChannelSync(cid: cid, telemetryTrigger: .websocketReconnect) {
            firstDone.fulfill()
        }
        XCTAssertEqual(syncHttpEntered.wait(timeout: .now() + 5), .success)

        // Fire overlapping channel_open while websocket_reconnect is in-flight!
        e2eEnabled.performE2eChannelSync(cid: cid, telemetryTrigger: .channelOpen) {
            secondDone.fulfill()
        }
        syncHttpGate.signal()
        await fulfillment(of: [firstDone, secondDone], timeout: 10)

        let snap = telemetry.snapshot()
        // Verify ZERO uncoalesced concurrent duplicate HTTP flights (`httpStatus != nil && duplicateOfInflight == true`)!
        let uncoalescedHttpDups = snap.syncEvents.filter { $0.httpStatus != nil && $0.duplicateOfInflight }
        XCTAssertTrue(
            uncoalescedHttpDups.isEmpty,
            "Expected 0 uncoalesced duplicate HTTP flights, got \(uncoalescedHttpDups)"
        )
        let enabledSnap = await enabledScheduler.snapshot()
        XCTAssertGreaterThanOrEqual(enabledSnap.totalDispatched, 1)

        // Verify exact 14-field CP05_5 JSON schema is 100% preserved.
        let jsonObj = try XCTUnwrap(JSONSerialization.jsonObject(with: try telemetry.exportJSON()) as? [String: Any])
        let syncEvents = try XCTUnwrap(jsonObj["sync_events"] as? [[String: Any]])
        XCTAssertFalse(syncEvents.isEmpty)
        let expectedKeys: Set<String> = [
            "sync_kind", "trigger", "scope_count", "queue_wait_ms", "http_rtt_ms",
            "crypto_apply_ms", "db_persist_ms", "duration_ms", "coalesced_count",
            "retry_count", "http_status", "result", "returned_events", "duplicate_of_inflight"
        ]
        for event in syncEvents {
            XCTAssertEqual(Set(event.keys), expectedKeys)
        }
    }
}
