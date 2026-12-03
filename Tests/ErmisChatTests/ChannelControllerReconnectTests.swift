import CoreData
import CryptoKit
import XCTest
@testable import ErmisChat

final class ChannelControllerReconnectTests: XCTestCase {
    private final class StubUpdater: ChannelUpdater {
        private let lock = NSLock()
        private var captured: [(query: ChannelQuery, recovery: Bool, completion: (Result<ChannelPayload, Error>) -> Void)] = []

        var queries: [ChannelQuery] {
            lock.lock(); defer { lock.unlock() }
            return captured.map(\.query)
        }

        var count: Int {
            lock.lock(); defer { lock.unlock() }
            return captured.count
        }

        override func update(
            channelQuery: ChannelQuery,
            isInRecoveryMode: Bool,
            onChannelCreated: ((ChannelId) -> Void)? = nil,
            completion: ((Result<ChannelPayload, Error>) -> Void)? = nil
        ) {
            lock.lock()
            captured.append((channelQuery, isInRecoveryMode, completion ?? { _ in }))
            lock.unlock()
        }

        func finish(_ index: Int, _ result: Result<ChannelPayload, Error>) {
            lock.lock()
            guard captured.indices.contains(index) else { lock.unlock(); return }
            let work = captured[index].completion
            lock.unlock()
            work(result)
        }
    }

    private func makeClient() throws -> ErmisClient {
        var config = ErmisClientConfig(
            apiKeyString: "fixture-key",
            endpointEnviroment: .init(baseURL: URL(string: "https://example.invalid")!),
            isErmis: false
        )
        config.localStorageScope = .inMemory
        config.localStorageNamespace = "channel-reconnect-test-\(UUID().uuidString)"
        config.isClientInActiveMode = false
        var environment = ErmisClient.Environment()
        environment.backgroundTaskSchedulerBuilder = { nil }
        environment.webSocketClientBuilder = nil
        let client = ErmisClient(
            config: config,
            clientId: "fixture",
            projectId: "project",
            rootProjectId: "project",
            chainId: 1,
            environment: environment,
            notificationTokenProvider: DefaultNotificationTokenProvider(),
            factory: ErmisClientFactory(config: config, environment: environment)
        )
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !client.databaseContainer.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)
        client.authenticationRepository.setToken(
            token: Token(
                rawValue: "fixture",
                userId: "user-a",
                clientId: "fixture",
                projectId: "project",
                chainId: 1,
                isErmis: false,
                expiration: nil
            ),
            completeTokenWaiters: true
        )
        return client
    }

    private func makeChannelPayload(cid: ChannelId, messages: [(id: String, cipher: [UInt8], createdAt: String)]) throws -> ChannelPayload {
        let messagesJSON = messages.map { item -> [String: Any] in
            [
                "id": item.id,
                "type": "regular",
                "user": ["id": "user-a", "project_id": "project"],
                "text": "",
                "mls_ciphertext": Data(item.cipher).base64EncodedString(),
                "mls_epoch": 5,
                "created_at": item.createdAt
            ]
        }
        let raw: [String: Any] = [
            "channel": [
                "cid": cid.rawValue,
                "type": cid.type.rawValue,
                "name": "QA E2EE Channel",
                "created_at": "2026-12-03T07:00:00.000Z",
                "updated_at": "2026-12-03T07:30:00.000Z",
                "member_count": 2,
                "mls_enabled": true,
                "mls_epoch": 5
            ],
            "messages": messagesJSON,
            "read": []
        ]
        return try JSONDecoder.default.decode(ChannelPayload.self, from: JSONSerialization.data(withJSONObject: raw))
    }

    private func makeController(cid: ChannelId) throws -> (ErmisClient, ChannelController, StubUpdater) {
        let client = try makeClient()
        let stub = StubUpdater(
            channelRepository: client.channelRepository,
            callRepository: client.callRepository,
            e2eRepository: client.e2eRepository,
            paginationStateHandler: client.makeMessagesPaginationStateHandler(),
            database: client.databaseContainer,
            apiClient: client.apiClient
        )
        var env = ChannelController.Environment()
        env.channelUpdaterBuilder = { _, _, _, _, _, _ in stub }
        let controller = ChannelController(
            channelQuery: ChannelQuery(cid: cid, pageSize: 25),
            channelListQuery: nil,
            client: client,
            environment: env,
            isChannelAlreadyCreated: true
        )
        return (client, controller, stub)
    }

    private func emit(_ state: WebSocketConnectionState, to controller: ChannelController) {
        controller.eventsController(controller.connectionEventsController, didReceiveEvent: ConnectionStatusUpdated(webSocketConnectionState: state))
    }

    private func awaitCount(_ expected: Int, _ stub: StubUpdater, file: StaticString = #filePath, line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in stub.count == expected }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 2), .completed, file: file, line: line)
    }

    private func drain() {
        let done = expectation(description: "drain")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { done.fulfill() }
        wait(for: [done], timeout: 1)
    }

    func testPaginationCallsDoNotMutateChannelQueryPaginationForSubsequentSynchronize() throws {
        let cid = try ChannelId(cid: "team:project:ios010-pagination")
        let (client, controller, stub) = try makeController(cid: cid)
        let seedPayload = try makeChannelPayload(
            cid: cid,
            messages: [("seed-msg-1", [1, 2, 3], "2026-12-03T07:20:00.000Z")]
        )
        try client.databaseContainer.writeAndWait { session in
            _ = try session.saveChannel(payload: seedPayload, query: nil, cache: nil)
        }
        // Populate local messages observer and simulate mid-history pagination state so loadNextMessages executes.
        XCTAssertEqual(controller.messages.count, 1)
        let payload = try makeChannelPayload(cid: cid, messages: [])

        controller.loadPreviousMessages(before: "older-msg-1", limit: 25)
        awaitCount(1, stub)
        XCTAssertEqual(stub.queries[0].pagination?.parameter, .lessThan("older-msg-1"))
        XCTAssertNil(controller.channelQuery.pagination?.parameter)
        stub.finish(0, .success(payload))

        controller.loadPageAroundMessageId("mid-msg-1", limit: 25)
        awaitCount(2, stub)
        XCTAssertEqual(stub.queries[1].pagination?.parameter, .around("mid-msg-1"))
        XCTAssertNil(controller.channelQuery.pagination?.parameter)
        stub.finish(1, .success(payload))

        controller.synchronize()
        awaitCount(3, stub)
        XCTAssertNil(stub.queries[2].pagination?.parameter)
        stub.finish(2, .success(payload))
        drain()
    }

    func testReconnectReloadsLatestPageAndCoalescesInFlightRefresh() throws {
        let cid = try ChannelId(cid: "team:project:ios010-reconnect")
        let (_, controller, stub) = try makeController(cid: cid)
        let payload = try makeChannelPayload(cid: cid, messages: [])

        // Unused controller must not fire on connect.
        emit(.connected(connectionId: "conn-0"), to: controller)
        drain()
        XCTAssertEqual(stub.count, 0)

        // Initial synchronize starts first latest-page request.
        let syncDone = expectation(description: "sync coalesced")
        controller.synchronize { error in
            XCTAssertNil(error)
            syncDone.fulfill()
        }
        awaitCount(1, stub)
        // Duplicate synchronize while in-flight coalesces.
        controller.synchronize()
        // Disconnecting and reconnecting while an older request is in-flight queues one follow-up.
        emit(.disconnected(source: .systemInitiated), to: controller)
        emit(.connected(connectionId: "conn-1"), to: controller)
        emit(.connected(connectionId: "conn-1"), to: controller)
        drain()
        XCTAssertEqual(stub.count, 1)

        stub.finish(0, .success(payload))
        wait(for: [syncDone], timeout: 2)
        awaitCount(2, stub)
        XCTAssertNil(stub.queries[1].pagination?.parameter)
        stub.finish(1, .success(payload))
        drain()
        XCTAssertEqual(stub.count, 2)

        // Subsequent disconnect -> reconnect triggers another fresh latest-page reload.
        emit(.disconnected(source: .systemInitiated), to: controller)
        emit(.connected(connectionId: "conn-2"), to: controller)
        awaitCount(3, stub)
        XCTAssertNil(stub.queries[2].pagination?.parameter)
        stub.finish(2, .success(payload))
        drain()
    }

    func testLatestPageReloadReLinksAllCachedOfflineDecryptDTOs() throws {
        let cid = try ChannelId(cid: "team:project:ios010-materialize")
        let client = try makeClient()
        let entries: [(id: String, cipher: [UInt8], text: String, createdAt: String)] = (1...8).map { i in
            (
                id: "offline-msg-\(i)",
                cipher: [UInt8(i), 10, 20, 30],
                text: "Offline plaintext \(i)",
                createdAt: String(format: "2026-12-03T07:29:%02d.000Z", 20 + i)
            )
        }

        // Seed state matching LogBugIOS010.zip:
        // 1) MLS /sync decrypted all 8 messages into MessageDecryptDTO.
        // 2) ChannelListController saved only the 8th message (last_message) as MessageDTO.
        let lastOnlyPayload = try makeChannelPayload(cid: cid, messages: [(entries[7].id, entries[7].cipher, entries[7].createdAt)])
        try client.databaseContainer.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            for entry in entries {
                let decrypt = MessageDecryptDTO.loadOrCreate(messageId: entry.id, context: context)
                decrypt.messageId = entry.id
                decrypt.text = entry.text
                decrypt.ciphertextHash = Data(SHA256.hash(data: Data(entry.cipher)))
            }
            _ = try session.saveChannel(payload: lastOnlyPayload, query: nil, cache: nil)
        }

        // Simulate latest-page reload on reconnect returning all 8 messages.
        let fullLatestPayload = try makeChannelPayload(
            cid: cid,
            messages: entries.map { ($0.id, $0.cipher, $0.createdAt) }
        )
        try client.databaseContainer.writeAndWait { session in
            let channelDTO = try XCTUnwrap(session.channel(cid: cid))
            channelDTO.cleanAllMessagesExcludingLocalOnly()
            _ = try session.saveChannel(payload: fullLatestPayload, query: nil, cache: nil)
        }

        client.databaseContainer.viewContext.performAndWait {
            for entry in entries {
                guard let dto = MessageDTO.load(id: entry.id, context: client.databaseContainer.viewContext),
                      let model = try? dto.asModel() else {
                    XCTFail("Missing materialized message \(entry.id)")
                    return
                }
                XCTAssertFalse(model.isEncrypted, "Message \(entry.id) should render decrypted")
                XCTAssertEqual(model.text, entry.text)
            }
        }
    }
}
