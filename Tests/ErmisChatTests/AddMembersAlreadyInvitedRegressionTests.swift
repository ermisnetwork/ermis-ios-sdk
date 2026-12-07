import CoreData
import XCTest
import open_mls_ios
@testable import ErmisChat

/// Regression tests for ios-015:
/// Inviting a user who is already in the group's pending list (or already an active member)
/// must return structured `ClientError.AddMembersAlreadyInvitedOrExisting`, refresh local Core Data
/// roster, and cleanly abort any racing MLS commit without stranding pending commits.
final class AddMembersAlreadyInvitedRegressionTests: XCTestCase {
    private final class SecureStore: MlsDeviceIdSecureStoring {
        var values: [UserId: String] = [:]
        func load(userId: UserId) throws -> String? { values[userId] }
        func save(deviceId: String, userId: UserId) throws { values[userId] = deviceId }
        func remove(userId: UserId) throws { values.removeValue(forKey: userId) }
    }

    private final class StubAPIClient: APIClient {
        var handler: ((String, String) -> Result<Data, Error>)?
        var recordedPaths: [String] = []

        override func request<Response: Decodable>(
            endpoint: Endpoint<Response>,
            completion: @escaping (Result<Response, Error>) -> Void
        ) {
            recordedPaths.append(endpoint.path.value)
            guard let handler else {
                completion(.failure(ClientError.Unexpected("No stub handler configured")))
                return
            }
            switch handler(endpoint.path.value, endpoint.method.rawValue) {
            case .success(let data):
                do {
                    completion(.success(try JSONDecoder.ermis.decode(Response.self, from: data)))
                } catch {
                    completion(.failure(error))
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    private func makeFixture(mlsEnabled: Bool) throws -> (
        cid: ChannelId,
        database: DatabaseContainer,
        api: StubAPIClient,
        mlsClient: MlsClient,
        e2e: E2eRepository,
        updater: ChannelUpdater,
        cleanup: () -> Void
    ) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ios015-\(UUID().uuidString)")
        let suite = "ios015-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: SecureStore())
        let mlsClient = MlsClient(storageFolderURL: root, deviceIdStore: deviceStore, userDefaults: defaults, importLegacyStorage: false)
        try mlsClient.setup(with: "user-b")

        let cid = try ChannelId(cid: "team:project:ios015-\(UUID().uuidString)")
        let database = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !database.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)

        let now = Date()
        let account = CurrentUserPayload(
            id: "user-b", projectId: "project", name: "User B", imageURL: nil,
            phone: nil, email: nil, role: .user, createdAt: now, updatedAt: now, deactivatedAt: nil,
            lastActiveAt: now, isOnline: true, isInvisible: false, isBanned: false, isBlocked: false,
            language: nil, isEmailVerified: true, bellBoyId: "", aboutMe: ""
        )
        let initialChannelJSON: [String: Any] = [
            "channel": [
                "cid": cid.rawValue,
                "type": "team",
                "mls_enabled": mlsEnabled,
                "created_at": "2026-12-05T07:00:00Z",
                "updated_at": "2026-12-05T07:00:00Z",
                "member_count": 2,
                "members": [
                    ["user_id": "user-a", "channel_role": "owner", "user": ["id": "user-a", "project_id": "project", "name": "User A"]],
                    ["user_id": "user-b", "channel_role": "member", "user": ["id": "user-b", "project_id": "project", "name": "User B"]]
                ]
            ],
            "messages": [],
            "read": []
        ]
        try database.writeAndWait { session in
            try session.saveCurrentUser(payload: account, projectId: "project")
            let payload = try JSONDecoder.ermis.decode(
                ChannelPayload.self,
                from: JSONSerialization.data(withJSONObject: initialChannelJSON)
            )
            _ = try session.saveChannel(payload: payload)
        }

        let base = try XCTUnwrap(URL(string: "https://ios015.invalid"))
        let encoder = DefaultRequestEncoder(baseURL: base, authURL: base, stickerURL: base, apiKey: APIKey("fixture"))
        let decoder = DefaultRequestDecoder()
        let config = URLSessionConfiguration.ephemeral
        let api = StubAPIClient(
            sessionConfiguration: config,
            requestEncoder: encoder,
            requestDecoder: decoder,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: encoder, decoder: decoder, sessionConfiguration: config)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: config))
        )
        let events = EventNotificationCenter(database: database)
        let e2e = E2eRepository(database: database, eventNotificationCenter: events, mlsClient: mlsClient, apiClient: api)
        let channelRepo = ChannelRepository(database: database, apiClient: api)
        let callRepo = CallRepository(apiClient: api)
        let updater = ChannelUpdater(
            channelRepository: channelRepo,
            callRepository: callRepo,
            e2eRepository: e2e,
            paginationStateHandler: MessagesPaginationStateHandler(),
            database: database,
            apiClient: api
        )

        return (cid, database, api, mlsClient, e2e, updater, {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        })
    }

    private func channelDetailWithPendingUserC(cid: ChannelId, mlsEnabled: Bool) throws -> Data {
        let json: [String: Any] = [
            "channel": [
                "cid": cid.rawValue,
                "type": "team",
                "mls_enabled": mlsEnabled,
                "created_at": "2026-12-05T07:00:00Z",
                "updated_at": "2026-12-05T07:05:00Z",
                "member_count": 3,
                "members": [
                    ["user_id": "user-a", "channel_role": "owner", "user": ["id": "user-a", "project_id": "project", "name": "User A"]],
                    ["user_id": "user-b", "channel_role": "member", "user": ["id": "user-b", "project_id": "project", "name": "User B"]],
                    ["user_id": "user-c", "channel_role": "pending", "user": ["id": "user-c", "project_id": "project", "name": "User C"]]
                ]
            ],
            "messages": [],
            "read": []
        ]
        return try JSONSerialization.data(withJSONObject: json)
    }

    func testE2eeAddMembersDetectsPendingUserReturnsTypedErrorAndRefreshesRoster() throws {
        let f = try makeFixture(mlsEnabled: true)
        defer { f.cleanup() }
        let rosterData = try channelDetailWithPendingUserC(cid: f.cid, mlsEnabled: true)
        f.api.handler = { path, _ in
            if path.contains("query") {
                return .success(rosterData)
            }
            return .failure(ClientError.Unexpected("Unexpected request path: \(path)"))
        }

        let done = expectation(description: "addMembers completes with typed error")
        var capturedError: Error?
        f.updater.addMembers(cid: f.cid, isMlsEnabled: true, userIds: ["user-c"]) { error in
            capturedError = error
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        let typed = try XCTUnwrap(capturedError as? ClientError.AddMembersAlreadyInvitedOrExisting)
        XCTAssertEqual(typed.pendingUserIds, ["user-c"])
        XCTAssertEqual(typed.activeMemberUserIds, [])
        XCTAssertFalse(f.api.recordedPaths.contains(where: { $0.contains("members") }))

        // Local Core Data roster must now contain user-c with pending role.
        try f.database.writeAndWait { session in
            let channel = try XCTUnwrap(session.channel(cid: f.cid))
            let userC = try XCTUnwrap(channel.members.first(where: { $0.user.userId == "user-c" }))
            XCTAssertEqual(userC.channelRoleRaw, MemberRole.pending.rawValue)
        }
    }

    func testNonE2eeAddMembersDetectsPendingUserReturnsTypedErrorAndRefreshesRoster() throws {
        let f = try makeFixture(mlsEnabled: false)
        defer { f.cleanup() }
        let rosterData = try channelDetailWithPendingUserC(cid: f.cid, mlsEnabled: false)
        f.api.handler = { path, _ in
            if path.contains("query") {
                return .success(rosterData)
            }
            return .failure(ClientError.Unexpected("Unexpected request path: \(path)"))
        }

        let done = expectation(description: "non-E2EE addMembers completes with typed error")
        var capturedError: Error?
        f.updater.addMembers(cid: f.cid, isMlsEnabled: false, userIds: ["user-c"]) { error in
            capturedError = error
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        let typed = try XCTUnwrap(capturedError as? ClientError.AddMembersAlreadyInvitedOrExisting)
        XCTAssertEqual(typed.pendingUserIds, ["user-c"])
        XCTAssertEqual(typed.activeMemberUserIds, [])
        XCTAssertFalse(f.api.recordedPaths.contains(where: { $0.contains("members") }))
    }

    func testRacingBellboyAlreadyInvitedErrorAbortsPendingMlsCommitCleanly() throws {
        let f = try makeFixture(mlsEnabled: true)
        defer { f.cleanup() }

        let provider = try XCTUnwrap(f.mlsClient.provider)
        let identity = try XCTUnwrap(f.mlsClient.identity)
        let group = try Group.createWithCid(provider: provider, founder: identity, cid: f.cid.rawValue)
        try group.saveState(provider: provider)

        let peerProvider = Provider()
        let peerIdentity = try Identity(provider: peerProvider, userId: "user-c")
        let keyPackage = try peerIdentity.keyPackage(provider: peerProvider)

        let epochBefore = try f.mlsClient.loadGroup(with: f.cid.rawValue).epoch()
        try f.e2e.prepareMembershipAdd(
            cid: f.cid,
            targets: ["user-c"],
            ghosts: [],
            keyPackages: [keyPackage]
        )
        XCTAssertTrue(try f.mlsClient.loadGroup(with: f.cid.rawValue).hasPendingCommit())

        f.e2e.membershipMutationSender = { _, settle in
            settle(ErmisApiError(
                type: .inputNotCorrect,
                statusCode: 400,
                message: "member_already_exists_or_invited: target members already exist or have a pending invite in this channel"
            ))
        }

        let done = expectation(description: "resumeMembershipMutation handles server race rejection")
        var capturedError: Error?
        try f.e2e.resumeMembershipMutation(cid: f.cid) { error in
            capturedError = error
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        let typed = try XCTUnwrap(capturedError as? ClientError.AddMembersAlreadyInvitedOrExisting)
        XCTAssertEqual(typed.pendingUserIds, ["user-c"])

        // Pending MLS commit and mutation store entry must be cleanly cleared so group stays operational.
        let reloaded = try f.mlsClient.loadGroup(with: f.cid.rawValue)
        XCTAssertFalse(reloaded.hasPendingCommit())
        XCTAssertEqual(reloaded.epoch(), epochBefore)
        XCTAssertNil(try f.mlsClient.membershipMutationStore().load(cid: f.cid.rawValue))
        XCTAssertTrue(reloaded.isOperational())
    }

    func testRacingBellboyGenericErrorWithMixedBatchDoesNotMisclassifyAllTargetsAsPending() throws {
        let f = try makeFixture(mlsEnabled: true)
        defer { f.cleanup() }

        let provider = try XCTUnwrap(f.mlsClient.provider)
        let identity = try XCTUnwrap(f.mlsClient.identity)
        let group = try Group.createWithCid(provider: provider, founder: identity, cid: f.cid.rawValue)
        try group.saveState(provider: provider)

        let peerProviderC = Provider()
        let keyPackageC = try Identity(provider: peerProviderC, userId: "user-c").keyPackage(provider: peerProviderC)
        let peerProviderD = Provider()
        let keyPackageD = try Identity(provider: peerProviderD, userId: "user-d").keyPackage(provider: peerProviderD)

        let epochBefore = try f.mlsClient.loadGroup(with: f.cid.rawValue).epoch()
        try f.e2e.prepareMembershipAdd(
            cid: f.cid,
            targets: ["user-c", "user-d"],
            ghosts: [],
            keyPackages: [keyPackageC, keyPackageD]
        )

        f.e2e.membershipMutationSender = { _, settle in
            settle(ErmisApiError(
                type: .inputNotCorrect,
                statusCode: 400,
                message: "member_already_exists_or_invited: target members already exist or have a pending invite in this channel"
            ))
        }

        let done = expectation(description: "mixed batch server rejection avoids misattribution")
        var capturedError: Error?
        try f.e2e.resumeMembershipMutation(cid: f.cid) { error in
            capturedError = error
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        let typed = try XCTUnwrap(capturedError as? ClientError.AddMembersAlreadyInvitedOrExisting)
        XCTAssertEqual(typed.pendingUserIds, [])
        XCTAssertEqual(typed.activeMemberUserIds, [])

        let reloaded = try f.mlsClient.loadGroup(with: f.cid.rawValue)
        XCTAssertFalse(reloaded.hasPendingCommit())
        XCTAssertEqual(reloaded.epoch(), epochBefore)
        XCTAssertNil(try f.mlsClient.membershipMutationStore().load(cid: f.cid.rawValue))
    }
}
