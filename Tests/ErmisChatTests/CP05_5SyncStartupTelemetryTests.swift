//
// Copyright 2026 Ermis Inc.
//

import CoreData
import CryptoKit
import Foundation
import XCTest
import open_mls_ios
@testable import ErmisChat

final class CP05_5SyncStartupTelemetryTests: XCTestCase {

    // MARK: - Test Doubles & Helpers

    private final class AtomicClock: @unchecked Sendable {
        private let lock = NSLock()
        private var currentMs: Double

        init(initialMs: Double = 1_000.0) {
            self.currentMs = initialMs
        }

        func now() -> Double {
            lock.lock()
            defer { lock.unlock() }
            return currentMs
        }

        func advance(by ms: Double) {
            lock.lock()
            currentMs += ms
            lock.unlock()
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

    private final class TelemetryFixtureURLProtocol: URLProtocol {
        static let lock = NSLock()
        static var handlers: [String: (URLRequest) throws -> (Int, Data)] = [:]

        static func register(host: String, handler: @escaping (URLRequest) throws -> (Int, Data)) {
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
            let hasHandler = handlers[host] != nil
            lock.unlock()
            return hasHandler
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        private static func readBody(from request: URLRequest) -> Data? {
            if let body = request.httpBody {
                return body
            }
            guard let stream = request.httpBodyStream else { return nil }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read > 0 {
                    data.append(buffer, count: read)
                } else {
                    break
                }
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
            var normalizedRequest = request
            if normalizedRequest.httpBody == nil, let streamed = Self.readBody(from: request) {
                normalizedRequest.httpBody = streamed
            }
            do {
                let (status, data) = try handler(normalizedRequest)
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: status,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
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

    private final class FixtureRequestEncoder: DefaultRequestEncoder {
        override func encodeRequest<ResponsePayload: Decodable>(
            for endpoint: Endpoint<ResponsePayload>,
            completion: @escaping (Result<URLRequest, Error>) -> Void
        ) {
            do {
                var request = URLRequest(url: baseURL.appendingPathComponent(endpoint.path.value))
                request.httpMethod = endpoint.method.rawValue
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue(
                    E2eeByteWireFormat.headerValue,
                    forHTTPHeaderField: E2eeByteWireFormat.headerName
                )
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

    private func makeFixtureAPIClient(
        host: String,
        telemetry: SyncStartupTelemetry
    ) throws -> APIClient {
        let baseURL = try XCTUnwrap(URL(string: "https://\(host)"))
        let encoder = FixtureRequestEncoder(
            baseURL: baseURL,
            authURL: baseURL,
            stickerURL: baseURL,
            apiKey: APIKey("cp055-test-key")
        )
        let decoder = DefaultRequestDecoder()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TelemetryFixtureURLProtocol.self]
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

    private static let expectedSyncKeys: Set<String> = [
        "sync_kind",
        "trigger",
        "scope_count",
        "queue_wait_ms",
        "http_rtt_ms",
        "crypto_apply_ms",
        "db_persist_ms",
        "duration_ms",
        "coalesced_count",
        "retry_count",
        "http_status",
        "result",
        "returned_events",
        "duplicate_of_inflight"
    ]

    // MARK: - 1. Exact 14-Field JSON Schema Tests

    func testExact14FieldJSONSchemaAcrossAllSyncKindsTriggersAndNullHttpStatus() throws {
        let clock = AtomicClock(initialMs: 10_000)
        let telemetry = SyncStartupTelemetry(clock: { clock.now() })
        telemetry.beginStartupSession(mode: .cold)

        // Cover all 3 sync_kinds and all 10 triggers, plus both integer and nil http_status.
        let kinds = SyncTelemetryKind.allCases
        let triggers = SyncTelemetryTrigger.allCases
        XCTAssertEqual(kinds.map(\.rawValue), ["global_sync", "channel_sync", "e2ee_scope_sync"])
        XCTAssertEqual(
            triggers.map(\.rawValue),
            [
                "cold_login",
                "warm_reload",
                "websocket_reconnect",
                "push_notification",
                "channel_open",
                "send_blocked",
                "channel_gap",
                "post_external_join",
                "manual_refresh",
                "periodic_poll"
            ]
        )

        for (index, trigger) in triggers.enumerated() {
            let kind = kinds[index % kinds.count]
            let scopeKey = SyncStartupTelemetry.scopeKey(for: ["team:channel-\(index)"])
            let handle = telemetry.beginSyncCall(
                syncKind: kind,
                trigger: trigger,
                scopeCount: index + 1,
                scopeKey: scopeKey,
                coalescedCount: index % 3
            )
            handle.setQueueWaitMs(12)
            clock.advance(by: 40)
            handle.addHttpRttMs(25)
            handle.addCryptoApplyMs(8)
            handle.addDbPersistMs(5)
            handle.setRetryCount(index % 2)

            if index % 2 == 0 {
                handle.finish(result: .success, returnedEvents: index * 2, httpStatus: 200)
            } else {
                // Explicitly nil http_status -> MUST serialize as `"http_status": null`!
                handle.finish(result: .error, returnedEvents: 0, httpStatus: nil)
            }
        }

        // Also record a coalesced event (always nil http_status).
        telemetry.recordCoalescedSyncCall(
            syncKind: .e2eeScopeSync,
            trigger: .websocketReconnect,
            scopeCount: 5,
            scopeKey: SyncStartupTelemetry.scopeKey(for: ["team:c1"]),
            coalescedCount: 4
        )

        let data = try telemetry.exportJSON()
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let syncEvents = try XCTUnwrap(jsonObject["sync_events"] as? [[String: Any]])
        XCTAssertEqual(syncEvents.count, triggers.count + 1)

        for (index, event) in syncEvents.enumerated() {
            XCTAssertEqual(
                Set(event.keys),
                Self.expectedSyncKeys,
                "Event \(index) must contain strictly the exact 14 CP05_5 keys"
            )
            if index < triggers.count {
                XCTAssertEqual(event["trigger"] as? String, triggers[index].rawValue)
                XCTAssertEqual(event["sync_kind"] as? String, kinds[index % kinds.count].rawValue)
                XCTAssertEqual(event["scope_count"] as? Int, index + 1)
                XCTAssertEqual(event["queue_wait_ms"] as? Int, 12)
                XCTAssertEqual(event["http_rtt_ms"] as? Int, 25)
                XCTAssertEqual(event["crypto_apply_ms"] as? Int, 8)
                XCTAssertEqual(event["db_persist_ms"] as? Int, 5)
                XCTAssertEqual(event["duration_ms"] as? Int, 40)
                XCTAssertEqual(event["coalesced_count"] as? Int, index % 3)
                XCTAssertEqual(event["retry_count"] as? Int, index % 2)
                XCTAssertEqual(event["duplicate_of_inflight"] as? Bool, false)
                if index % 2 == 0 {
                    XCTAssertEqual(event["http_status"] as? Int, 200)
                    XCTAssertEqual(event["result"] as? String, "success")
                    XCTAssertEqual(event["returned_events"] as? Int, index * 2)
                } else {
                    XCTAssertTrue(
                        event["http_status"] is NSNull,
                        "nil http_status must be explicitly encoded as JSON null"
                    )
                    XCTAssertEqual(event["result"] as? String, "error")
                    XCTAssertEqual(event["returned_events"] as? Int, 0)
                }
            } else {
                XCTAssertTrue(event["http_status"] is NSNull)
                XCTAssertEqual(event["result"] as? String, "coalesced")
                XCTAssertEqual(event["coalesced_count"] as? Int, 4)
            }
        }

        // Verify raw JSON text contains literal `"http_status":null`.
        let jsonString = try telemetry.exportJSONString()
        XCTAssertTrue(jsonString.contains("\"http_status\":null"))
    }

    // MARK: - 2. duplicate_of_inflight Tracking & Cleanup on Error/Cancel/Deinit

    func testDuplicateOfInflightTrackingAndCleanupOnErrorCancelAndDeinit() {
        let clock = AtomicClock(initialMs: 5_000)
        let telemetry = SyncStartupTelemetry(clock: { clock.now() })

        // Normalized scope keys must match regardless of input order or duplicate elements.
        let keyA = SyncStartupTelemetry.scopeKey(for: ["team:b", "team:a", "team:b"])
        let keyB = SyncStartupTelemetry.scopeKey(for: ["team:a", "team:b"])
        XCTAssertEqual(keyA, keyB)

        let first = telemetry.beginSyncCall(
            syncKind: .e2eeScopeSync,
            trigger: .coldLogin,
            scopeCount: 2,
            scopeKey: keyA
        )
        XCTAssertFalse(first.duplicateOfInflight)
        XCTAssertTrue(telemetry.isInFlight(syncKind: .e2eeScopeSync, scopeKey: keyB))
        XCTAssertEqual(telemetry.activeInFlightCount, 1)

        // Overlapping same kind + same normalized scopes => duplicate_of_inflight = true.
        let second = telemetry.beginSyncCall(
            syncKind: .e2eeScopeSync,
            trigger: .channelOpen,
            scopeCount: 2,
            scopeKey: keyB
        )
        XCTAssertTrue(second.duplicateOfInflight)
        XCTAssertEqual(telemetry.activeInFlightCount, 2)

        // Overlapping DIFFERENT sync_kind with same scopes => duplicate_of_inflight = false.
        let channelKind = telemetry.beginSyncCall(
            syncKind: .channelSync,
            trigger: .channelOpen,
            scopeCount: 1,
            scopeKey: keyA
        )
        XCTAssertFalse(channelKind.duplicateOfInflight)
        XCTAssertEqual(telemetry.activeInFlightCount, 3)

        // Finishing first with error still leaves second in-flight (refcount = 1).
        first.finish(result: .error, returnedEvents: 0, httpStatus: 503)
        XCTAssertTrue(telemetry.isInFlight(syncKind: .e2eeScopeSync, scopeKey: keyA))

        // Finishing second with cancelled clears keyA completely.
        second.finish(result: .cancelled, returnedEvents: 0, httpStatus: nil)
        XCTAssertFalse(telemetry.isInFlight(syncKind: .e2eeScopeSync, scopeKey: keyA))

        // Dropping a handle without calling finish still releases in-flight on deinit.
        do {
            let abandoned = telemetry.beginSyncCall(
                syncKind: .globalSync,
                trigger: .periodicPoll,
                scopeCount: 1,
                scopeKey: keyA
            )
            XCTAssertFalse(abandoned.duplicateOfInflight)
            XCTAssertTrue(telemetry.isInFlight(syncKind: .globalSync, scopeKey: keyA))
        }
        XCTAssertFalse(telemetry.isInFlight(syncKind: .globalSync, scopeKey: keyA))

        channelKind.finish(result: .success, returnedEvents: 0, httpStatus: 200)
        XCTAssertEqual(telemetry.activeInFlightCount, 0)

        // Subsequent call after cleanup is NOT a duplicate.
        let third = telemetry.beginSyncCall(
            syncKind: .e2eeScopeSync,
            trigger: .manualRefresh,
            scopeCount: 2,
            scopeKey: keyA
        )
        XCTAssertFalse(third.duplicateOfInflight)
        third.finish(result: .success, returnedEvents: 3, httpStatus: 200)
        XCTAssertEqual(telemetry.activeInFlightCount, 0)

        let events = telemetry.snapshot().syncEvents
        XCTAssertEqual(events.map(\.duplicateOfInflight), [false, true, false, false])
    }

    // MARK: - 3. All 9 Startup Phases, Overlapping Spans & Idempotent Milestones

    func testAll9StartupPhasesOverlappingSpansAndIdempotentMilestones() throws {
        let clock = AtomicClock(initialMs: 2_000)
        let telemetry = SyncStartupTelemetry(clock: { clock.now() })
        telemetry.beginStartupSession(mode: .cold)

        XCTAssertEqual(
            StartupPhase.allCases.map(\.rawValue),
            [
                "auth",
                "channel_query",
                "wasm_or_native_init",
                "group_info",
                "external_join",
                "receipt",
                "scope_sync",
                "first_channel_ready",
                "first_send_ready"
            ]
        )

        // Phase 1: auth [0..100]
        let auth = telemetry.beginStartupPhase(.auth)
        clock.advance(by: 100)
        auth.end()

        // Phase 2 & 3 overlapping: channel_query [100..260], wasm_or_native_init [120..200]
        let channelQuery = telemetry.beginStartupPhase(.channelQuery)
        clock.advance(by: 20)
        let nativeInit = telemetry.beginStartupPhase(.wasmOrNativeInit)
        clock.advance(by: 80)
        nativeInit.end()
        clock.advance(by: 60)
        channelQuery.end()

        // Phase 4: multiple overlapping group_info spans: [260..360] (100ms) & [300..420] (120ms)
        let gi1 = telemetry.beginStartupPhase(.groupInfo)
        clock.advance(by: 40)
        let gi2 = telemetry.beginStartupPhase(.groupInfo)
        clock.advance(by: 60)
        gi1.end() // 260..360 (100ms)
        clock.advance(by: 60)
        gi2.end() // 300..420 (120ms)

        // Phase 5 & 6 overlapping: external_join [420..620] containing receipt [500..590]
        let extJoin = telemetry.beginStartupPhase(.externalJoin)
        clock.advance(by: 80)
        let receipt = telemetry.beginStartupPhase(.receipt)
        clock.advance(by: 90)
        receipt.end()
        clock.advance(by: 30)
        extJoin.end()

        // Phase 7: scope_sync [620..740]
        let scopeSync = telemetry.beginStartupPhase(.scopeSync)
        clock.advance(by: 120)
        scopeSync.end()

        // Phase 8: first_channel_ready at t = 740ms (idempotent!)
        XCTAssertTrue(telemetry.markStartupMilestone(.firstChannelReady))
        clock.advance(by: 50)
        XCTAssertFalse(telemetry.markStartupMilestone(.firstChannelReady))

        // Phase 9: first_send_ready at t = 900ms (idempotent!)
        clock.advance(by: 110)
        XCTAssertTrue(telemetry.markStartupMilestone(.firstSendReady))
        clock.advance(by: 100)
        XCTAssertFalse(telemetry.markStartupMilestone(.firstSendReady))

        let snap = telemetry.snapshot()
        XCTAssertEqual(snap.sessionMode, .cold)
        XCTAssertEqual(Set(snap.phaseSummary.keys), Set(StartupPhase.allCases.map(\.rawValue)))

        // Verify overlapping aggregation on group_info:
        // wall-clock: [260..420] = 160ms, cumulative: 100 + 120 = 220ms, count = 2.
        let giSummary = try XCTUnwrap(snap.phaseSummary["group_info"])
        XCTAssertEqual(giSummary.startMs, 260)
        XCTAssertEqual(giSummary.endMs, 420)
        XCTAssertEqual(giSummary.durationMs, 160)
        XCTAssertEqual(giSummary.cumulativeMs, 220)
        XCTAssertEqual(giSummary.count, 2)

        // Verify first_channel_ready & first_send_ready idempotency & timestamps.
        let readySummary = try XCTUnwrap(snap.phaseSummary["first_channel_ready"])
        XCTAssertEqual(readySummary.endMs, 740)
        XCTAssertEqual(readySummary.durationMs, 740)
        XCTAssertEqual(readySummary.count, 1)

        let sendSummary = try XCTUnwrap(snap.phaseSummary["first_send_ready"])
        XCTAssertEqual(sendSummary.endMs, 900)
        XCTAssertEqual(sendSummary.durationMs, 900)
        XCTAssertEqual(sendSummary.count, 1)

        // Starting a warm session resets t0 & milestone idempotency.
        clock.advance(by: 1_000)
        telemetry.beginStartupSession(mode: .warm)
        clock.advance(by: 55)
        XCTAssertTrue(telemetry.markStartupMilestone(.firstSendReady))
        let warmSnap = telemetry.snapshot()
        XCTAssertEqual(warmSnap.sessionMode, .warm)
        XCTAssertEqual(warmSnap.phaseSummary["first_send_ready"]?.endMs, 55)
        XCTAssertEqual(warmSnap.phaseSummary["first_send_ready"]?.count, 1)
    }

    // MARK: - 4. Ring Buffer Eviction, Drop Counters, Observers & Concurrency Safety

    func testRingBufferEvictionPreservesDropCountsAndFullPhaseSummary() throws {
        let clock = AtomicClock(initialMs: 0)
        let telemetry = SyncStartupTelemetry(
            syncEventCapacity: 4,
            startupSpanCapacity: 4,
            clock: { clock.now() }
        )
        telemetry.beginStartupSession(mode: .cold)

        for i in 0..<10 {
            let handle = telemetry.beginSyncCall(
                syncKind: .globalSync,
                trigger: .periodicPoll,
                scopeCount: i + 1,
                scopeKey: SyncStartupTelemetry.scopeKey(for: ["team:\(i)"])
            )
            clock.advance(by: 5)
            handle.finish(result: .success, returnedEvents: i, httpStatus: 200)

            XCTAssertTrue(telemetry.recordStartupSpan(phase: .groupInfo, startMs: i * 10, endMs: i * 10 + 10))
        }

        let snap = telemetry.snapshot()
        XCTAssertEqual(snap.syncEventCapacity, 4)
        XCTAssertEqual(snap.startupSpanCapacity, 4)
        XCTAssertEqual(snap.droppedSyncEvents, 6)
        XCTAssertEqual(snap.droppedStartupSpans, 6)
        XCTAssertEqual(snap.syncEvents.count, 4)
        XCTAssertEqual(snap.syncEvents.map(\.scopeCount), [7, 8, 9, 10])
        XCTAssertEqual(snap.startupSpans.count, 4)
        XCTAssertEqual(snap.startupSpans.map(\.startMs), [60, 70, 80, 90])

        // Phase summary must remain mathematically exact across ALL 10 spans despite ring eviction!
        let giSummary = try XCTUnwrap(snap.phaseSummary["group_info"])
        XCTAssertEqual(giSummary.startMs, 0)
        XCTAssertEqual(giSummary.endMs, 100)
        XCTAssertEqual(giSummary.durationMs, 100)
        XCTAssertEqual(giSummary.cumulativeMs, 100)
        XCTAssertEqual(giSummary.count, 10)
    }

    func testOptInObserverAddRemoveAndReentrantSnapshotDoesNotDeadlock() {
        final class AtomicCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() {
                lock.lock(); value += 1; lock.unlock()
            }
            var current: Int {
                lock.lock(); defer { lock.unlock() }; return value
            }
        }

        let telemetry = SyncStartupTelemetry()
        let counter = AtomicCounter()

        let token = telemetry.addObserver { _ in
            // Re-entrant snapshot() inside observer proves observers run outside telemetry lock.
            _ = telemetry.snapshot()
            counter.increment()
        }

        let h1 = telemetry.beginSyncCall(
            syncKind: .channelSync,
            trigger: .manualRefresh,
            scopeCount: 1,
            scopeKey: SyncStartupTelemetry.scopeKey(for: ["team:1"])
        )
        h1.finish(result: .success, returnedEvents: 1, httpStatus: 200)
        telemetry.markStartupMilestone(.firstChannelReady)

        XCTAssertEqual(counter.current, 2)

        telemetry.removeObserver(token)
        telemetry.markStartupMilestone(.firstSendReady)

        XCTAssertEqual(counter.current, 2)

        telemetry.reset()
        let resetSnap = telemetry.snapshot()
        XCTAssertTrue(resetSnap.syncEvents.isEmpty)
        XCTAssertTrue(resetSnap.startupSpans.isEmpty)
        XCTAssertTrue(resetSnap.phaseSummary.isEmpty)
        XCTAssertEqual(resetSnap.sessionMode, .unknown)
    }

    func testConcurrentThreadSafetyUnderDispatchQueueAndSwiftTasks() async throws {
        let telemetry = SyncStartupTelemetry(syncEventCapacity: 64, startupSpanCapacity: 64)
        telemetry.beginStartupSession(mode: .reconnect)

        let queue = DispatchQueue(label: "cp055.telemetry.stress", attributes: .concurrent)
        let group = DispatchGroup()

        for i in 0..<40 {
            group.enter()
            queue.async {
                let handle = telemetry.beginSyncCall(
                    syncKind: SyncTelemetryKind.allCases[i % 3],
                    trigger: SyncTelemetryTrigger.allCases[i % SyncTelemetryTrigger.allCases.count],
                    scopeCount: (i % 10) + 1,
                    scopeKey: SyncStartupTelemetry.scopeKey(for: ["team:concurrent-\(i % 5)"])
                )
                handle.setQueueWaitMs(Double(i % 7))
                handle.addHttpRttMs(Double(i % 15))
                handle.addCryptoApplyMs(Double(i % 4))
                handle.addDbPersistMs(Double(i % 3))
                handle.finish(result: i % 5 == 0 ? .error : .success, returnedEvents: i % 4, httpStatus: i % 5 == 0 ? nil : 200)
                group.leave()
            }
        }

        await withTaskGroup(of: Void.self) { taskGroup in
            for i in 0..<40 {
                taskGroup.addTask {
                    let span = telemetry.beginStartupPhase(.groupInfo)
                    _ = telemetry.snapshot()
                    span.end()
                    if i % 10 == 0 {
                        _ = try? telemetry.exportJSON()
                    }
                    if i % 7 == 0 {
                        let tok = telemetry.addObserver { _ in }
                        telemetry.removeObserver(tok)
                    }
                }
            }
        }

        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(telemetry.activeInFlightCount, 0)

        let snap = telemetry.snapshot()
        XCTAssertEqual(snap.syncEvents.count + snap.droppedSyncEvents, 40)
        XCTAssertEqual(snap.phaseSummary["group_info"]?.count, 40)
        let exported = try telemetry.exportJSON()
        XCTAssertGreaterThan(exported.count, 0)
    }

    // MARK: - 5. Zero Leakage of Plaintext, Token, PIN, Key, or IDs

    func testZeroLeakageOfSecretsAndIdentifiersInExportedJSON() throws {
        let telemetry = SyncStartupTelemetry()
        telemetry.beginStartupSession(mode: .cold)

        let sensitiveStrings = [
            "team:secret-channel-id-987654",
            "messaging:user-alice-private-room",
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.SECRET_JWT_PAYLOAD.SIGN",
            "SUPER_SECRET_PLAINTEXT_BODY_12345",
            "SENSITIVE_SECRET_849201",
            "MLS_PRIVATE_SIGNING_KEY_DEADBEEF",
            "user_id_alice_secret_777",
            "group_id_raw_opaque_xyz"
        ]

        // Even when raw channel/group IDs are passed to `scopeKey`, they must be SHA-256 hashed
        // internally and never appear in the exported JSON.
        let handle = telemetry.beginSyncCall(
            syncKind: .e2eeScopeSync,
            trigger: .coldLogin,
            scopeCount: sensitiveStrings.count,
            scopeKey: SyncStartupTelemetry.scopeKey(for: sensitiveStrings)
        )
        handle.finish(result: .success, returnedEvents: 3, httpStatus: 200)
        telemetry.markStartupMilestone(.firstChannelReady)
        telemetry.markStartupMilestone(.firstSendReady)

        let exported = try telemetry.exportJSONString(prettyPrinted: true)
        for secret in sensitiveStrings {
            XCTAssertFalse(
                exported.contains(secret),
                "Exported telemetry JSON must NEVER contain sensitive string: \(secret)"
            )
        }
        // Also ensure no scopeKey hash itself leaked into the exported JSON.
        let hash = SyncStartupTelemetry.scopeKey(for: sensitiveStrings)
        XCTAssertFalse(exported.contains(hash))
    }

    // MARK: - 6. Real APIClient Transport Tests (All 3 sync_kinds + Capabilities + Errors)

    func testRealAPIClientSyncEndpointsEmitAllThreeSyncKindsAndAuthCapabilitiesSpan() throws {
        let host = "cp055-api-\(UUID().uuidString.lowercased()).invalid"
        let clock = AtomicClock(initialMs: 100)
        let telemetry = SyncStartupTelemetry(clock: { clock.now() })
        telemetry.beginStartupSession(mode: .warm)

        TelemetryFixtureURLProtocol.register(host: host) { request in
            clock.advance(by: 15)
            let path = request.url?.path ?? ""
            if path == "/v1/capabilities" {
                let json = #"{"api_version":1,"features":{"self_remove_implicit":true,"e2ee_invite_join_mode":true,"kp_health_v2":true}}"#
                return (200, Data(json.utf8))
            }
            if path == "/sync" {
                let json = #"{"channels":{"team:proj:c1":{"events":[],"has_more":false}},"removed_channels":{"events":[{"cid":"team:proj:old","removal_type":"channel_deleted","removed_at":"2026-12-30T00:00:00Z"}],"has_more":false}}"#
                return (200, Data(json.utf8))
            }
            if path.hasPrefix("/v1/e2ee/channels/") && path.hasSuffix("/sync") {
                let json = #"{"events":[],"has_more":false}"#
                return (200, Data(json.utf8))
            }
            if path == "/v1/e2ee/scope_sync" {
                let json = #"{"channels":{"team:proj:c2":{"events":[],"has_more":false}}}"#
                return (200, Data(json.utf8))
            }
            if path == "/e2ee/scope_sync" {
                return (503, Data(#"{"code":1,"message":"Service Unavailable"}"#.utf8))
            }
            return (404, Data("{}".utf8))
        }
        defer { TelemetryFixtureURLProtocol.unregister(host: host) }

        let api = try makeFixtureAPIClient(host: host, telemetry: telemetry)

        // 1. Capabilities -> auth startup phase span
        let capExp = expectation(description: "capabilities")
        api.fetchServerCapabilities(forceRefresh: true) { _ in capExp.fulfill() }
        wait(for: [capExp], timeout: 5)

        // 2. POST /sync (.e2eSync) -> global_sync
        let globalExp = expectation(description: "global_sync")
        let syncBody = E2eSyncRequestBody(
            cursors: ["team:proj:c1": ScopeSyncCursorPayload(createdAt: "2026-12-30T00:00:00.000000Z", eventId: "00000000-0000-0000-0000-000000000000")]
        )
        api.request(endpoint: .e2eSync(body: syncBody)) { result in
            if case .failure(let error) = result { XCTFail("global_sync failed: \(error)") }
            globalExp.fulfill()
        }
        wait(for: [globalExp], timeout: 5)

        // 3. GET /v1/e2ee/channels/{type}/{id}/sync (.e2eChannelSync) -> channel_sync
        let cid = try ChannelId(cid: "team:proj:c1")
        let chanExp = expectation(description: "channel_sync")
        api.request(endpoint: .e2eChannelSync(cid: cid, since: 0)) { result in
            if case .failure(let error) = result { XCTFail("channel_sync failed: \(error)") }
            chanExp.fulfill()
        }
        wait(for: [chanExp], timeout: 5)

        // 4. POST /v1/e2ee/scope_sync (.mlsControl("v1/e2ee/scope_sync")) -> e2ee_scope_sync
        let scopeExp = expectation(description: "e2ee_scope_sync")
        let scopeBody = E2eSyncRequestBody(
            cursors: ["team:proj:c2": ScopeSyncCursorPayload(createdAt: "2026-12-30T00:00:00.000000Z", eventId: "00000000-0000-0000-0000-000000000000")]
        )
        let scopeEndpoint = Endpoint<E2eSyncPayload>(
            path: .mlsControl("v1/e2ee/scope_sync"),
            method: .post,
            body: scopeBody,
            needDeviceId: true
        )
        api.request(endpoint: scopeEndpoint) { result in
            if case .failure(let error) = result { XCTFail("e2ee_scope_sync failed: \(error)") }
            scopeExp.fulfill()
        }
        wait(for: [scopeExp], timeout: 5)

        // 5. Legacy POST /e2ee/scope_sync returning HTTP 503 -> e2ee_scope_sync error with http_status = 503 & retries!
        let legacyErrExp = expectation(description: "legacy_e2ee_scope_sync_error")
        let legacyEndpoint = Endpoint<E2eSyncPayload>(
            path: .mlsControl("e2ee/scope_sync"),
            method: .post,
            body: scopeBody,
            needDeviceId: true
        )
        api.request(endpoint: legacyEndpoint) { result in
            if case .success = result { XCTFail("Expected HTTP 503 failure") }
            legacyErrExp.fulfill()
        }
        wait(for: [legacyErrExp], timeout: 10)

        let snap = telemetry.snapshot()
        XCTAssertEqual(telemetry.activeInFlightCount, 0)
        XCTAssertEqual(snap.phaseSummary["auth"]?.count, 1)
        XCTAssertEqual(snap.syncEvents.count, 4)
        XCTAssertEqual(snap.syncEvents.map(\.syncKind), [.globalSync, .channelSync, .e2eeScopeSync, .e2eeScopeSync])
        XCTAssertEqual(snap.syncEvents.map(\.httpStatus), [200, 200, 200, 503])
        XCTAssertEqual(snap.syncEvents.map(\.result), [.success, .success, .success, .error])
        XCTAssertEqual(snap.syncEvents.map(\.scopeCount), [1, 1, 1, 1])
        XCTAssertEqual(snap.syncEvents[0].returnedEvents, 1) // 1 removed_channels event
        XCTAssertGreaterThanOrEqual(snap.syncEvents[0].httpRttMs, 15)
    }

    // MARK: - 7. Real MlsClient.setup (`wasm_or_native_init`) & ErmisClient Wiring

    func testRealMlsClientSetupEmitsNativeInitSpanOnceAndErmisClientExposesTelemetry() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp055-mls-\(UUID().uuidString)")
        let suite = "cp055-mls-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let telemetry = SyncStartupTelemetry()
        telemetry.beginStartupSession(mode: .cold)
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: MockSecureStore())
        let mlsClient = MlsClient(
            storageFolderURL: root,
            deviceIdStore: deviceStore,
            userDefaults: defaults,
            importLegacyStorage: false
        )
        mlsClient.syncStartupTelemetry = telemetry

        XCTAssertFalse(mlsClient.hasExistingDatabase(for: "alice"))
        try mlsClient.setup(with: "alice")
        XCTAssertTrue(mlsClient.hasExistingDatabase(for: "alice"))
        // Second setup on already-initialized client is a no-op and must not add another init span.
        try mlsClient.setup(with: "alice")

        let snap = telemetry.snapshot()
        XCTAssertEqual(snap.phaseSummary["wasm_or_native_init"]?.count, 1)

        // Verify ErmisClient exposes public `syncStartupTelemetry` wired to all child components.
        var config = ErmisClientConfig(
            apiKeyString: "cp055-client-key",
            endpointEnviroment: .init(baseURL: try XCTUnwrap(URL(string: "https://cp055-client.invalid"))),
            isErmis: false
        )
        config.isLocalStorageEnabled = false
        let client = ErmisClient(config: config, token: nil, notificationTokenProvider: nil)
        XCTAssertTrue(client.apiClient.syncStartupTelemetry === client.syncStartupTelemetry)
        XCTAssertTrue(client.mlsClient.syncStartupTelemetry === client.syncStartupTelemetry)
        XCTAssertTrue(client.e2eRepository.syncStartupTelemetry === client.syncStartupTelemetry)
        XCTAssertTrue(client.messageRepository.syncStartupTelemetry === client.syncStartupTelemetry)
        XCTAssertTrue(client.channelRepository.syncStartupTelemetry === client.syncStartupTelemetry)
        let exported = try client.syncStartupTelemetry.exportJSON()
        XCTAssertGreaterThan(exported.count, 0)
    }

    // MARK: - 8. Real E2eRepository Sync, Decrypt, Coalescing, GroupInfo, ExternalJoin & Receipt

    func testRealE2eRepositorySyncDecryptCoalescingAndReadinessTelemetry() throws {
        let host = "cp055-e2e-\(UUID().uuidString.lowercased()).invalid"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp055-e2e-\(UUID().uuidString)")
        let suite = "cp055-e2e-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            TelemetryFixtureURLProtocol.unregister(host: host)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let telemetry = SyncStartupTelemetry()
        telemetry.beginStartupSession(mode: .cold)

        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: MockSecureStore())
        let mlsClient = MlsClient(
            storageFolderURL: root,
            deviceIdStore: deviceStore,
            userDefaults: defaults,
            importLegacyStorage: false
        )
        mlsClient.syncStartupTelemetry = telemetry
        try mlsClient.setup(with: "bob")

        let cid = try ChannelId(cid: "team:proj:cp055-sync-room")
        let database = makeInMemoryDatabase()
        try database.writeAndWait { session in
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

        // Alice creates an MLS group, adds Bob, and encrypts one real E2EE message for sync.
        let aliceProvider = Provider()
        let aliceIdentity = try Identity(provider: aliceProvider, userId: "alice")
        let aliceGroup = try Group.createWithCid(provider: aliceProvider, founder: aliceIdentity, cid: cid.rawValue)
        let bobProvider = try XCTUnwrap(mlsClient.provider)
        let bobIdentity = try XCTUnwrap(mlsClient.identity)
        let bobKp = try bobIdentity.keyPackage(provider: bobProvider)
        let bundle = try aliceGroup.addMembers(provider: aliceProvider, sender: aliceIdentity, newMembers: [bobKp])
        try aliceGroup.mergePendingCommit(provider: aliceProvider)
        try aliceGroup.saveState(provider: aliceProvider)
        let tree = aliceGroup.exportRatchetTree()
        let bobGroup = try Group.joinWithWelcome(
            provider: bobProvider,
            welcome: try XCTUnwrap(bundle.welcome),
            ratchetTree: tree
        )
        try bobGroup.saveState(provider: bobProvider)

        let msgId = UUID().uuidString.lowercased()
        let plaintextSecret = "CP055_SECRET_E2EE_TEXT_NEVER_LEAK"
        let payload = E2ePayload(text: plaintextSecret, attachments: [], stickerUrl: nil)
        let ciphertext = try aliceGroup.createMessage(
            provider: aliceProvider,
            sender: aliceIdentity,
            plaintext: try JSONEncoder().encode(payload)
        )
        try aliceGroup.saveState(provider: aliceProvider)

        let syncRequestBarrier = DispatchSemaphore(value: 0)
        let syncReleaseBarrier = DispatchSemaphore(value: 0)
        let syncCallCountLock = NSLock()
        var syncCallCount = 0

        let ciphertextBase64 = Data(ciphertext).base64EncodedString()
        let syncEventId = UUID().uuidString.lowercased()
        let syncResponseJSON = """
        {
          "channels": {
            "\(cid.rawValue)": {
              "events": [
                {
                  "event_id": "\(syncEventId)",
                  "type": "application",
                  "created_at": "2026-12-30T10:00:00.000000Z",
                  "data": {
                    "id": "\(msgId)",
                    "cid": "\(cid.rawValue)",
                    "type": "regular",
                    "content_type": "mls",
                    "mls_ciphertext": "\(ciphertextBase64)",
                    "mls_epoch": \(aliceGroup.epoch()),
                    "group_generation": 0,
                    "created_at": "2026-12-30T10:00:00.000000Z",
                    "user": { "id": "alice", "name": "Alice" }
                  }
                }
              ],
              "has_more": false,
              "next_cursor": {
                "created_at": "2026-12-30T10:00:00.000000Z",
                "event_id": "\(syncEventId)"
              }
            }
          }
        }
        """

        TelemetryFixtureURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            if path == "/sync" {
                syncCallCountLock.lock()
                syncCallCount += 1
                let count = syncCallCount
                syncCallCountLock.unlock()
                if count == 1 {
                    syncRequestBarrier.signal()
                    _ = syncReleaseBarrier.wait(timeout: .now() + 5)
                    return (200, Data(syncResponseJSON.utf8))
                }
                return (200, Data(#"{"channels":{"\#(cid.rawValue)":{"events":[],"has_more":false}}}"#.utf8))
            }
            if path.hasSuffix("/generation") {
                let genJSON = """
                {
                  "group_generation": 0,
                  "current_epoch": \(aliceGroup.epoch()),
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
                return (200, Data(genJSON.utf8))
            }
            if path.hasSuffix("/group_info") {
                let giBytes = try aliceGroup.exportGroupInfo(
                    provider: aliceProvider,
                    sender: aliceIdentity,
                    withRatchetTree: true
                )
                let giHash = SHA256.hash(data: giBytes).map { String(format: "%02x", $0) }.joined()
                let giJSON = """
                {
                  "channel": {
                    "cid": "\(cid.rawValue)",
                    "type": "team",
                    "mls_enabled": true,
                    "created_at": "2026-12-30T00:00:00Z",
                    "updated_at": "2026-12-30T00:00:00Z",
                    "member_count": 2
                  },
                  "messages": [],
                  "read": [],
                  "group_info": "\(giBytes.base64EncodedString())",
                  "epoch": \(aliceGroup.epoch()),
                  "group_generation": 0,
                  "hash": "\(giHash)",
                  "is_stale": false
                }
                """
                return (200, Data(giJSON.utf8))
            }
            return (200, Data("{}".utf8))
        }

        let api = try makeFixtureAPIClient(host: host, telemetry: telemetry)
        let eventsCenter = EventNotificationCenter(database: database)
        let e2e = E2eRepository(
            database: database,
            eventNotificationCenter: eventsCenter,
            mlsClient: mlsClient,
            apiClient: api
        )
        e2e.syncStartupTelemetry = telemetry

        // 1. Trigger a real channel_open sync and coalesce a second overlapping send_blocked sync while in-flight.
        let syncDone = expectation(description: "e2e_sync_done")
        e2e.performE2eChannelSync(cid: cid, telemetryTrigger: .channelOpen) {
            syncDone.fulfill()
        }
        XCTAssertEqual(syncRequestBarrier.wait(timeout: .now() + 5), .success)

        // While HTTP #1 is paused in-flight, request a coalesced send_blocked sync on the same channel.
        e2e.performE2eChannelSync(cid: cid, telemetryTrigger: .sendBlocked)
        syncReleaseBarrier.signal()
        wait(for: [syncDone], timeout: 10)

        // Give the trailing coalesced drain a moment to settle if scheduled.
        let settleExp = expectation(description: "settle_sync")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) { settleExp.fulfill() }
        wait(for: [settleExp], timeout: 5)

        // 2. Verify real decryption behavior is completely intact!
        var decryptedText: String?
        database.viewContext.performAndWait {
            decryptedText = MessageDecryptDTO.load(messageId: msgId, context: database.viewContext)?.text
        }
        XCTAssertEqual(decryptedText, plaintextSecret)

        // 3. Exercise real fetchAuthoritativeGroupInfo -> `.groupInfo` span.
        let giExp = expectation(description: "group_info")
        e2e.fetchAuthoritativeGroupInfo(cid: cid) { result in
            if case .failure(let error) = result { XCTFail("group_info failed: \(error)") }
            giExp.fulfill()
        }
        wait(for: [giExp], timeout: 5)

        // 4. Exercise ensureE2eeReady -> `.firstChannelReady` milestone.
        let readyExp = expectation(description: "ensure_ready")
        e2e.ensureE2eeReady(for: cid) { _ in readyExp.fulfill() }
        wait(for: [readyExp], timeout: 5)

        let snap = telemetry.snapshot()
        XCTAssertEqual(telemetry.activeInFlightCount, 0)

        // Verify coalesced record was emitted with `duplicate_of_inflight = true` and `http_status = nil`.
        let coalescedEvents = snap.syncEvents.filter { $0.result == .coalesced }
        XCTAssertFalse(coalescedEvents.isEmpty, "Expected coalesced sync event while sync was in-flight")
        XCTAssertEqual(coalescedEvents.first?.trigger, .sendBlocked)
        XCTAssertNil(coalescedEvents.first?.httpStatus)
        XCTAssertEqual(coalescedEvents.first?.duplicateOfInflight, true)

        // Verify executed sync call record captured real HTTP 200, returned_events = 1, and scope_sync span.
        let executedEvents = snap.syncEvents.filter { $0.result == .success && $0.trigger == .channelOpen }
        XCTAssertEqual(executedEvents.count, 1)
        XCTAssertEqual(executedEvents[0].syncKind, .globalSync)
        XCTAssertEqual(executedEvents[0].scopeCount, 1)
        XCTAssertEqual(executedEvents[0].httpStatus, 200)
        XCTAssertEqual(executedEvents[0].returnedEvents, 1)
        XCTAssertEqual(executedEvents[0].duplicateOfInflight, false)

        // Verify startup phase spans recorded for native init, scope_sync, group_info, and first_channel_ready.
        XCTAssertEqual(snap.phaseSummary["wasm_or_native_init"]?.count, 1)
        XCTAssertGreaterThanOrEqual(snap.phaseSummary["scope_sync"]?.count ?? 0, 1)
        XCTAssertEqual(snap.phaseSummary["group_info"]?.count, 1)
        XCTAssertEqual(snap.phaseSummary["first_channel_ready"]?.count, 1)

        // Verify zero leakage of plaintext or channel ID in exported JSON!
        let exported = try telemetry.exportJSONString()
        XCTAssertFalse(exported.contains(plaintextSecret))
        XCTAssertFalse(exported.contains(cid.rawValue))
        XCTAssertFalse(exported.contains(msgId))
    }

    // MARK: - 9. Real ExternalJoin + Receipt Spans & Real E2EE Send (`first_send_ready`)

    func testRealExternalJoinReceiptSpansAndFirstSendReadyIdempotency() throws {
        let host = "cp055-join-send-\(UUID().uuidString.lowercased()).invalid"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp055-js-\(UUID().uuidString)")
        let suite = "cp055-js-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            TelemetryFixtureURLProtocol.unregister(host: host)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let telemetry = SyncStartupTelemetry()
        telemetry.beginStartupSession(mode: .cold)

        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: MockSecureStore())
        let mlsClient = MlsClient(
            storageFolderURL: root,
            deviceIdStore: deviceStore,
            userDefaults: defaults,
            importLegacyStorage: false
        )
        mlsClient.syncStartupTelemetry = telemetry
        try mlsClient.setup(with: "bob")

        let cid = try ChannelId(cid: "team:proj:cp055-join-send-room")
        let database = makeInMemoryDatabase()
        let bobAccount = try JSONDecoder.ermis.decode(
            CurrentUserPayload.self,
            from: Data(#"{"id":"bob","name":"Bob"}"#.utf8)
        )
        try database.writeAndWait { session in
            try session.saveCurrentUser(payload: bobAccount, projectId: "proj")
            guard let ctx = session as? NSManagedObjectContext else { return }
            let channel = ChannelDTO.loadOrCreate(cid: cid, context: ctx, cache: nil)
            channel.mlsEnabled = true
            let user = UserDTO.loadOrCreate(id: "bob", projectId: "proj", context: ctx, cache: nil)
            user.projectId = "proj"
            let member = MemberDTO.loadOrCreate(userId: "bob", channelId: cid, context: ctx, cache: nil)
            member.user = user
            member.channelRoleRaw = MemberRole.member.rawValue
            member.memberCreatedAt = Date(timeIntervalSince1970: 1_700_000_000).bridgeDate
            channel.membership = member
            channel.members.insert(member)
        }

        // Alice creates a group and exposes GroupInfo for Bob to External Join.
        let aliceProvider = Provider()
        let aliceIdentity = try Identity(provider: aliceProvider, userId: "alice")
        let aliceGroup = try Group.createWithCid(provider: aliceProvider, founder: aliceIdentity, cid: cid.rawValue)
        let giBytes = try aliceGroup.exportGroupInfo(
            provider: aliceProvider,
            sender: aliceIdentity,
            withRatchetTree: true
        )

        let stateLock = NSLock()
        var submittedExternalJoin = false
        var submittedCommitSha = ""
        var submittedGiSha = ""
        var submittedEpoch: UInt64 = 0
        var submittedOpId = ""

        TelemetryFixtureURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/group_info") {
                let giHash = SHA256.hash(data: giBytes).map { String(format: "%02x", $0) }.joined()
                let json = """
                {
                  "channel": {
                    "cid": "\(cid.rawValue)",
                    "type": "team",
                    "mls_enabled": true,
                    "created_at": "2026-12-30T00:00:00Z",
                    "updated_at": "2026-12-30T00:00:00Z",
                    "member_count": 2
                  },
                  "messages": [],
                  "read": [],
                  "group_info": "\(giBytes.base64EncodedString())",
                  "epoch": \(aliceGroup.epoch()),
                  "group_generation": 0,
                  "hash": "\(giHash)",
                  "is_stale": false
                }
                """
                return (200, Data(json.utf8))
            }
            if path.contains("/external_join/operations/") {
                let opId = path.components(separatedBy: "/external_join/operations/").last ?? ""
                stateLock.lock()
                let accepted = submittedExternalJoin && opId == submittedOpId
                let commitSha = submittedCommitSha
                let giSha = submittedGiSha
                let epoch = submittedEpoch
                stateLock.unlock()
                if !accepted {
                    let json = """
                    {
                      "version": 1,
                      "operation_id": "\(opId)",
                      "cid": "\(cid.rawValue)",
                      "state": "outcome_unknown"
                    }
                    """
                    return (200, Data(json.utf8))
                }
                let json = """
                {
                  "version": 1,
                  "operation_id": "\(opId)",
                  "cid": "\(cid.rawValue)",
                  "state": "accepted",
                  "group_generation": 0,
                  "epoch": \(epoch),
                  "commit_sha256": "\(commitSha)",
                  "group_info_sha256": "\(giSha)",
                  "event_id": "\(UUID().uuidString.lowercased())"
                }
                """
                return (200, Data(json.utf8))
            }
            if path.hasSuffix("/external_join") {
                if let body = request.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let opId = obj["operation_id"] as? String,
                   let commitB64 = obj["commit"] as? String,
                   let commitData = Data(base64Encoded: commitB64),
                   let giB64 = obj["group_info"] as? String,
                   let giData = Data(base64Encoded: giB64),
                   let epoch = obj["epoch"] as? Int {
                    stateLock.lock()
                    submittedExternalJoin = true
                    submittedOpId = opId
                    submittedEpoch = UInt64(epoch)
                    submittedCommitSha = SHA256.hash(data: commitData).map { String(format: "%02x", $0) }.joined()
                    submittedGiSha = SHA256.hash(data: giData).map { String(format: "%02x", $0) }.joined()
                    stateLock.unlock()
                }
                return (200, Data(#"{"channel":{"cid":"\#(cid.rawValue)","type":"team","mls_enabled":true,"created_at":"2026-12-30T00:00:00Z","updated_at":"2026-12-30T00:00:00Z","member_count":2},"messages":[],"read":[]}"#.utf8))
            }
            if path.hasSuffix("/message") {
                var root = try XCTUnwrap(
                    request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                )
                var msg = try XCTUnwrap(root["message"] as? [String: Any])
                msg["msg_seq"] = 1
                msg["device_id"] = mlsClient.currentDeviceId ?? "device-bob"
                msg["user"] = ["id": "bob", "name": "Bob", "project_id": "proj"]
                msg["created_at"] = "2026-12-30T10:05:00Z"
                msg["updated_at"] = "2026-12-30T10:05:00Z"
                root["message"] = msg
                return (200, try JSONSerialization.data(withJSONObject: root))
            }
            return (200, Data("{}".utf8))
        }

        let api = try makeFixtureAPIClient(host: host, telemetry: telemetry)
        let eventsCenter = EventNotificationCenter(database: database)
        let e2e = E2eRepository(
            database: database,
            eventNotificationCenter: eventsCenter,
            mlsClient: mlsClient,
            apiClient: api
        )
        e2e.syncStartupTelemetry = telemetry

        let messageRepo = MessageRepository(
            database: database,
            apiClient: api,
            e2eRepository: e2e
        )
        messageRepo.syncStartupTelemetry = telemetry

        // 1. Run real externalJoinChannel -> emits `group_info`, `external_join`, and `receipt` spans!
        let joinExp = expectation(description: "external_join")
        e2e.externalJoinChannel(cid: cid) { error in
            XCTAssertNil(error, "externalJoinChannel should succeed: \(String(describing: error))")
            joinExp.fulfill()
        }
        wait(for: [joinExp], timeout: 10)

        // 2. Send TWO real E2EE messages -> `first_send_ready` must be recorded ONCE (idempotent)!
        func enqueueAndSend(text: String) throws -> String {
            let msgId = UUID().uuidString.lowercased()
            try database.writeAndWait { session in
                let dto = try session.createNewMessage(
                    in: cid,
                    messageId: msgId,
                    text: text,
                    quotedMessageId: nil
                )
                dto.localMessageState = .pendingSend
            }
            let sendExp = expectation(description: "send_\(msgId)")
            messageRepo.sendMessage(with: msgId) { result in
                if case .failure(let error) = result {
                    XCTFail("E2EE sendMessage failed: \(error)")
                }
                sendExp.fulfill()
            }
            wait(for: [sendExp], timeout: 10)
            return msgId
        }

        _ = try enqueueAndSend(text: "FIRST_SECRET_SEND_PLAINTEXT")
        _ = try enqueueAndSend(text: "SECOND_SECRET_SEND_PLAINTEXT")

        let snap = telemetry.snapshot()
        XCTAssertEqual(snap.phaseSummary["group_info"]?.count, 1)
        XCTAssertEqual(snap.phaseSummary["external_join"]?.count, 1)
        XCTAssertEqual(snap.phaseSummary["receipt"]?.count, 1, "Fresh join skips pre-POST receipt and runs post-POST receipt fallback on legacy server without inline receipt")
        XCTAssertEqual(snap.phaseSummary["first_send_ready"]?.count, 1, "first_send_ready must be idempotent")

        // Ensure zero leakage of message plaintexts!
        let exported = try telemetry.exportJSONString()
        XCTAssertFalse(exported.contains("FIRST_SECRET_SEND_PLAINTEXT"))
        XCTAssertFalse(exported.contains("SECOND_SECRET_SEND_PLAINTEXT"))
        XCTAssertFalse(exported.contains(cid.rawValue))
    }

    // MARK: - 10. Real APIClient Cancellation & Real ChannelListUpdater (`channel_query`) + Reconnect Mode

    func testRealAPIClientCancellationEmitsCancelledResultWithNullHttpStatusAndCleansInFlight() throws {
        let host = "cp055-cancel-\(UUID().uuidString.lowercased()).invalid"
        let telemetry = SyncStartupTelemetry()
        telemetry.beginStartupSession(mode: .reconnect)

        TelemetryFixtureURLProtocol.register(host: host) { _ in
            throw URLError(.cancelled)
        }
        defer { TelemetryFixtureURLProtocol.unregister(host: host) }

        let api = try makeFixtureAPIClient(host: host, telemetry: telemetry)
        let body = E2eSyncRequestBody(
            cursors: ["team:proj:cancel-room": ScopeSyncCursorPayload(createdAt: "2026-12-30T00:00:00.000000Z", eventId: "00000000-0000-0000-0000-000000000000")]
        )
        let exp = expectation(description: "cancelled_sync")
        api.request(endpoint: .e2eSync(body: body)) { result in
            if case .success = result { XCTFail("Expected cancellation failure") }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        XCTAssertEqual(telemetry.activeInFlightCount, 0)
        let snap = telemetry.snapshot()
        XCTAssertEqual(snap.sessionMode, .reconnect)
        XCTAssertEqual(snap.syncEvents.count, 1)
        let event = try XCTUnwrap(snap.syncEvents.first)
        XCTAssertEqual(event.syncKind, .globalSync)
        XCTAssertEqual(event.trigger, .websocketReconnect)
        XCTAssertEqual(event.result, .cancelled)
        XCTAssertNil(event.httpStatus)
        XCTAssertEqual(event.returnedEvents, 0)
        XCTAssertFalse(event.duplicateOfInflight)

        let jsonStr = try telemetry.exportJSONString()
        XCTAssertTrue(jsonStr.contains("\"http_status\":null"))
        XCTAssertFalse(jsonStr.contains("team:proj:cancel-room"))
    }

    func testRealChannelListUpdaterEmitsChannelQueryPhaseSpan() throws {
        let host = "cp055-chquery-\(UUID().uuidString.lowercased()).invalid"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp055-chq-\(UUID().uuidString)")
        let suite = "cp055-chq-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            TelemetryFixtureURLProtocol.unregister(host: host)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let telemetry = SyncStartupTelemetry()
        telemetry.beginStartupSession(mode: .cold)

        TelemetryFixtureURLProtocol.register(host: host) { _ in
            return (200, Data(#"{"channels":[]}"#.utf8))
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
        let eventsCenter = EventNotificationCenter(database: database)
        let e2e = E2eRepository(
            database: database,
            eventNotificationCenter: eventsCenter,
            mlsClient: mlsClient,
            apiClient: api
        )
        e2e.syncStartupTelemetry = telemetry

        let updater = ChannelListUpdater(database: database, apiClient: api, e2eRepository: e2e)
        let query = ChannelListQuery(filter: .equal(.projectId, to: "proj"))
        let exp = expectation(description: "channel_query_done")
        updater.update(channelListQuery: query, userId: "bob") { result in
            if case .failure(let error) = result { XCTFail("channel_query failed: \(error)") }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        let snap = telemetry.snapshot()
        XCTAssertEqual(snap.phaseSummary["channel_query"]?.count, 1)
    }

    func testRealChannelControllerFirstChannelReadyRespectsE2eeBoundary() throws {
        var config = ErmisClientConfig(
            apiKeyString: "cp055-cc-key",
            endpointEnviroment: .init(baseURL: URL(string: "https://cp055-cc.invalid")!),
            isErmis: false
        )
        config.localStorageScope = .inMemory
        config.localStorageNamespace = "cp055-cc-\(UUID().uuidString)"
        config.isClientInActiveMode = false
        config.shouldInitializeMls = false
        var env = ErmisClient.Environment()
        env.backgroundTaskSchedulerBuilder = { nil }
        env.webSocketClientBuilder = nil
        let client = ErmisClient(
            config: config,
            clientId: "cp055-cc",
            projectId: "proj",
            rootProjectId: "proj",
            chainId: 1,
            environment: env,
            notificationTokenProvider: DefaultNotificationTokenProvider(),
            factory: ErmisClientFactory(config: config, environment: env)
        )
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !client.databaseContainer.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)
        client.syncStartupTelemetry.beginStartupSession(mode: .cold)

        final class FixedPayloadChannelUpdater: ChannelUpdater {
            let payload: ChannelPayload
            init(
                payload: ChannelPayload,
                client: ErmisClient
            ) {
                self.payload = payload
                super.init(
                    channelRepository: client.channelRepository,
                    callRepository: client.callRepository,
                    e2eRepository: client.e2eRepository,
                    paginationStateHandler: client.makeMessagesPaginationStateHandler(),
                    database: client.databaseContainer,
                    apiClient: client.apiClient
                )
            }

            override func update(
                channelQuery: ChannelQuery,
                isInRecoveryMode: Bool,
                onChannelCreated: ((ChannelId) -> Void)? = nil,
                completion: ((Result<ChannelPayload, Error>) -> Void)? = nil
            ) {
                completion?(.success(payload))
            }
        }

        func makePayload(cid: ChannelId, mlsEnabled: Bool) throws -> ChannelPayload {
            let raw: [String: Any] = [
                "channel": [
                    "cid": cid.rawValue,
                    "type": cid.type.rawValue,
                    "name": "Channel",
                    "created_at": "2026-12-30T00:00:00.000Z",
                    "updated_at": "2026-12-30T00:00:00.000Z",
                    "member_count": 2,
                    "mls_enabled": mlsEnabled
                ],
                "messages": [],
                "read": []
            ]
            return try JSONDecoder.default.decode(
                ChannelPayload.self,
                from: JSONSerialization.data(withJSONObject: raw)
            )
        }

        // 1. E2EE channel synchronize must NOT prematurely mark `first_channel_ready`.
        let e2eeCid = try ChannelId(cid: "team:proj:cp055-e2ee-cc")
        let e2eePayload = try makePayload(cid: e2eeCid, mlsEnabled: true)
        var e2eeEnv = ChannelController.Environment()
        e2eeEnv.channelUpdaterBuilder = { _, _, _, _, _, _ in
            FixedPayloadChannelUpdater(payload: e2eePayload, client: client)
        }
        let e2eeController = ChannelController(
            channelQuery: ChannelQuery(cid: e2eeCid),
            channelListQuery: nil,
            client: client,
            environment: e2eeEnv,
            isChannelAlreadyCreated: true
        )
        let e2eeDone = expectation(description: "e2ee_cc_sync")
        e2eeController.synchronize { error in
            XCTAssertNil(error)
            e2eeDone.fulfill()
        }
        wait(for: [e2eeDone], timeout: 5)
        XCTAssertNil(client.syncStartupTelemetry.snapshot().phaseSummary["first_channel_ready"])

        // 2. Non-E2EE channel synchronize DOES mark `first_channel_ready` (and stays idempotent on repeat).
        let plainCid = try ChannelId(cid: "team:proj:cp055-plain-cc")
        let plainPayload = try makePayload(cid: plainCid, mlsEnabled: false)
        var plainEnv = ChannelController.Environment()
        plainEnv.channelUpdaterBuilder = { _, _, _, _, _, _ in
            FixedPayloadChannelUpdater(payload: plainPayload, client: client)
        }
        let plainController = ChannelController(
            channelQuery: ChannelQuery(cid: plainCid),
            channelListQuery: nil,
            client: client,
            environment: plainEnv,
            isChannelAlreadyCreated: true
        )
        let plainDone1 = expectation(description: "plain_cc_sync_1")
        plainController.synchronize { error in
            XCTAssertNil(error)
            plainDone1.fulfill()
        }
        wait(for: [plainDone1], timeout: 5)

        let plainDone2 = expectation(description: "plain_cc_sync_2")
        plainController.synchronize { error in
            XCTAssertNil(error)
            plainDone2.fulfill()
        }
        wait(for: [plainDone2], timeout: 5)

        let snap = client.syncStartupTelemetry.snapshot()
        XCTAssertEqual(snap.phaseSummary["first_channel_ready"]?.count, 1)
    }
}
