import CoreData
import XCTest
@testable import ErmisChat

final class PA4ProfileSnapshotsTests: XCTestCase {
    private func makeInMemoryDatabase() -> DatabaseContainer {
        let database = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !database.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)
        return database
    }

    private func tearDownDatabase(_ database: DatabaseContainer) {
        for context in database.allContext { context.performAndWait { context.reset() } }
        for store in database.persistentStoreCoordinator.persistentStores {
            try? database.persistentStoreCoordinator.remove(store)
        }
    }

    func testChannelListTopLevelUsersHydrateCoreDataAndPreserveEmailPhone() throws {
        let database = makeInMemoryDatabase()
        defer { tearDownDatabase(database) }

        let projectId = "proj-pa4"
        let channelListJSON = """
        {
          "channels": [
            {
              "channel": {
                "cid": "messaging:\(projectId):dm1",
                "type": "messaging",
                "created_at": "2026-12-22T00:00:00.000Z",
                "updated_at": "2026-12-22T00:00:00.000Z",
                "member_count": 2,
                "mls_enabled": false
              },
              "messages": [],
              "read": []
            }
          ],
          "users": {
            "alice": {"name": "Alice Snapshot", "avatar": "https://cdn.test/a1.png", "v": 1000},
            "bob": {"name": "Bob Snapshot", "avatar": "https://cdn.test/b1.png", "v": 1000}
          }
        }
        """

        let payload = try JSONDecoder.default.decode(ChannelListPayload.self, from: Data(channelListJSON.utf8))
        XCTAssertEqual(payload.users?.count, 2)

        try database.writeAndWait { session in
            // Pre-seed bob with email and phone so we prove mergeProfileSnapshots preserves them.
            let seedBob = UserDTO.loadOrCreate(id: "bob", projectId: projectId, context: session as! NSManagedObjectContext, cache: nil)
            seedBob.projectId = projectId
            seedBob.name = "bob"
            seedBob.email = "bob@example.com"
            seedBob.phone = "+84900000001"

            _ = session.saveChannelList(payload: payload, query: nil)

            let bob = try XCTUnwrap(session.user(id: "bob", projectId: projectId))
            XCTAssertEqual(bob.name, "Bob Snapshot")
            XCTAssertEqual(bob.imageURL?.absoluteString, "https://cdn.test/b1.png")
            XCTAssertEqual(bob.email, "bob@example.com")
            XCTAssertEqual(bob.phone, "+84900000001")

            let alice = try XCTUnwrap(session.user(id: "alice", projectId: projectId))
            XCTAssertEqual(alice.name, "Alice Snapshot")
            XCTAssertEqual(alice.imageURL?.absoluteString, "https://cdn.test/a1.png")
        }
    }

    func testUserProfileUpdatedEventEnforcesMonotonicVersionAndUpdatesCoreData() throws {
        let database = makeInMemoryDatabase()
        defer { tearDownDatabase(database) }

        let projectId = "proj-pa4"
        let middleware = UserUpdateMiddleware()

        let initialEventJSON = """
        {
          "type": "user.profile.updated",
          "cid": "*",
          "created_at": "2026-12-22T01:00:00.000Z",
          "project_id": "\(projectId)",
          "user_id": "bob",
          "name": "Bob V2",
          "avatar": "https://cdn.test/b2.png",
          "v": 2000
        }
        """
        let staleEventJSON = """
        {
          "type": "user.profile.updated",
          "cid": "*",
          "created_at": "2026-12-22T00:59:00.000Z",
          "project_id": "\(projectId)",
          "user_id": "bob",
          "name": "Bob Stale",
          "avatar": "https://cdn.test/stale.png",
          "v": 1500
        }
        """
        let freshEventJSON = """
        {
          "type": "user.profile.updated",
          "cid": "*",
          "created_at": "2026-12-22T01:05:00.000Z",
          "project_id": "\(projectId)",
          "user_id": "bob",
          "name": "Bob Live",
          "avatar": "https://cdn.test/b3.png",
          "v": 3000
        }
        """

        let initialEvent = try JSONDecoder.default.decode(EventPayload.self, from: Data(initialEventJSON.utf8)).event()
        let staleEvent = try JSONDecoder.default.decode(EventPayload.self, from: Data(staleEventJSON.utf8)).event()
        let freshEvent = try JSONDecoder.default.decode(EventPayload.self, from: Data(freshEventJSON.utf8)).event()

        XCTAssertTrue(initialEvent is UserProfileUpdatedEventDTO)

        try database.writeAndWait { session in
            let seedBob = UserDTO.loadOrCreate(id: "bob", projectId: projectId, context: session as! NSManagedObjectContext, cache: nil)
            seedBob.projectId = projectId
            seedBob.email = "bob@example.com"
            seedBob.phone = "+84900000001"

            _ = middleware.handle(event: initialEvent, session: session)
            let afterInitial = try XCTUnwrap(session.user(id: "bob", projectId: projectId))
            XCTAssertEqual(afterInitial.name, "Bob V2")
            XCTAssertEqual(afterInitial.imageURL?.absoluteString, "https://cdn.test/b2.png")

            // Stale v=1500 < 2000 must be ignored
            _ = middleware.handle(event: staleEvent, session: session)
            let afterStale = try XCTUnwrap(session.user(id: "bob", projectId: projectId))
            XCTAssertEqual(afterStale.name, "Bob V2")
            XCTAssertEqual(afterStale.imageURL?.absoluteString, "https://cdn.test/b2.png")

            // Fresh v=3000 updates name/avatar and preserves email/phone
            _ = middleware.handle(event: freshEvent, session: session)
            let afterFresh = try XCTUnwrap(session.user(id: "bob", projectId: projectId))
            XCTAssertEqual(afterFresh.name, "Bob Live")
            XCTAssertEqual(afterFresh.imageURL?.absoluteString, "https://cdn.test/b3.png")
            XCTAssertEqual(afterFresh.email, "bob@example.com")
            XCTAssertEqual(afterFresh.phone, "+84900000001")

            let domainEvent = (freshEvent as? EventDTO)?.toDomainEvent(session: session) as? UserProfileUpdatedEvent
            XCTAssertEqual(domainEvent?.user.name, "Bob Live")
            XCTAssertEqual(domainEvent?.version, 3000)
        }
    }

    func testSocialPayloadsDecodeOptionalUsersMap() throws {
        let friendsJSON = """
        {"friends":[{"user_id":"bob","since":"2026-12-22T00:00:00Z","online":true}],"total":1,"users":{"bob":{"name":"Bob Friend","avatar":"https://cdn.test/bf.png","v":4000}}}
        """
        let friends = try JSONDecoder.default.decode(ListFriendsPayload.self, from: Data(friendsJSON.utf8))
        XCTAssertEqual(friends.users?["bob"]?.name, "Bob Friend")
        XCTAssertEqual(friends.users?["bob"]?.v, 4000)

        let blocksJSON = """
        {"blocks":[],"users":{"mallory":{"name":"Mallory","v":4001}}}
        """
        let blocks = try JSONDecoder.default.decode(ListBlocksPayload.self, from: Data(blocksJSON.utf8))
        XCTAssertEqual(blocks.users?["mallory"]?.name, "Mallory")
    }

    func testLocalProfileUpdatePreventsStaleBellboySnapshotRevert() throws {
        let database = makeInMemoryDatabase()
        defer { tearDownDatabase(database) }

        let projectId = "proj-pa4"
        let selfId = "0xa35db1c776c21ae79567d5d53f6f359b2090f50f"
        let staleVersion: Int64 = 1_700_000_000_000
        let localUpdateVersion: Int64 = 1_700_000_005_000
        let newerRemoteVersion: Int64 = 1_700_000_060_000

        try database.writeAndWait { session in
            let stale = UserProfileSnapshotPayload(name: "Test Sync", avatar: nil, v: staleVersion)
            _ = session.mergeProfileSnapshots([selfId: stale], projectId: projectId, cache: nil)
            XCTAssertEqual(session.user(id: selfId, projectId: projectId)?.name, "Test Sync")

            // Simulate authoritative self update on ermis_end_user
            database.profileSnapshotVersionStore.recordLocalUpdate(
                userId: selfId,
                projectId: projectId,
                version: localUpdateVersion
            )
            let selfUser = try XCTUnwrap(session.user(id: selfId, projectId: projectId))
            selfUser.name = "Khoa Khều"

            // Subsequent Bellboy contacts/channel snapshot with stale v must NOT revert name
            _ = session.mergeProfileSnapshots([selfId: stale], projectId: projectId, cache: nil)
            XCTAssertEqual(session.user(id: selfId, projectId: projectId)?.name, "Khoa Khều")

            // Newer remote snapshot (v > localUpdateVersion) must still apply
            let remote = UserProfileSnapshotPayload(name: "Khoa Remote", avatar: nil, v: newerRemoteVersion)
            _ = session.mergeProfileSnapshots([selfId: remote], projectId: projectId, cache: nil)
            XCTAssertEqual(session.user(id: selfId, projectId: projectId)?.name, "Khoa Remote")
        }
    }
}
