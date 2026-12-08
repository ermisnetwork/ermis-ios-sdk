import XCTest
import CoreData
@testable import ErmisChat

final class VersionJumpLegacyStoreMigrationTests: XCTestCase {
    private final class InMemoryDeviceSecureStore: MlsDeviceIdSecureStoring {
        var values: [String: String] = [:]
        func load(userId: String) throws -> String? { values[userId] }
        func save(deviceId: String, userId: String) throws { values[userId] = deviceId }
        func remove(userId: String) throws { values.removeValue(forKey: userId) }
    }

    private func makeFactory(
        apiKey: String,
        storageFolder: URL,
        scope: ErmisLocalStorageScope,
        appGroupSuite: String
    ) -> ErmisClientFactory {
        var config = ErmisClientConfig(
            apiKeyString: apiKey,
            endpointEnviroment: EndpointEnviroment(baseURL: URL(string: "https://example.invalid")!)
        )
        config.isLocalStorageEnabled = true
        config.localStorageFolderURL = storageFolder
        config.localStorageScope = scope
        config.applicationGroupIdentifier = appGroupSuite
        return ErmisClientFactory(config: config, environment: .init())
    }

    private func createLegacyStore(at url: URL, populate: (NSManagedObjectContext) -> Void) throws {
        guard let modelURL = Bundle.ermisChat.url(forResource: "ErmisChatModel", withExtension: "momd"),
              let model = NSManagedObjectModel(contentsOf: modelURL) else {
            XCTFail("Missing ErmisChatModel.momd")
            return
        }
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url)
        defer { try? coordinator.remove(store) }
        let ctx = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        ctx.persistentStoreCoordinator = coordinator
        var saveErr: Error?
        ctx.performAndWait {
            populate(ctx)
            do { try ctx.save() } catch { saveErr = error }
        }
        if let saveErr { throw saveErr }
    }

    func testPostLogoutLegacyStoreWithPreservedDecryptsMigratesForOwningUser() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vj-ios-logout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let apiKey = "vj-key-\(UUID().uuidString.prefix(8))"
        let userId = "user-vj-owner"
        let suite = "group.ermis.vj.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let legacyURL = root.appendingPathComponent(apiKey)
        try createLegacyStore(at: legacyURL) { ctx in
            // Exact legacy logout state: 0 CurrentUserDTO rows, preserved MessageDecryptDTO.
            let decrypt = NSEntityDescription.insertNewObject(forEntityName: "MessageDecryptDTO", into: ctx)
            decrypt.setValue("msg-legacy-decrypted-1", forKey: "messageId")
            decrypt.setValue("preserved-e2ee-plaintext", forKey: "text")
        }

        let deviceStore = MlsDeviceIdStore(defaults: defaults, secureStore: InMemoryDeviceSecureStore())
        _ = deviceStore.canonicalDeviceId(for: userId, createIfNeeded: true)

        let destFolder = root.appendingPathComponent("users", isDirectory: true)
        try FileManager.default.createDirectory(at: destFolder, withIntermediateDirectories: true)
        let destinationURL = destFolder.appendingPathComponent("ermis.sqlite")

        let factory = makeFactory(apiKey: apiKey, storageFolder: root, scope: .user(userId), appGroupSuite: suite)
        try factory.migrateLegacyStoreIfOwned(
            legacyURL: legacyURL,
            destinationURL: destinationURL,
            userId: userId,
            deviceIdStore: deviceStore
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: destinationURL.path))
        let markerKey = "ermis_user_store_migration_v1_\(ErmisClientFactory.storageNamespace(apiKey: apiKey, userId: userId))"
        XCTAssertEqual(defaults.string(forKey: markerKey), "migrated")

        // Verify preserved MessageDecryptDTO is present in migrated store.
        let modelURL = try XCTUnwrap(Bundle.ermisChat.url(forResource: "ErmisChatModel", withExtension: "momd"))
        let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let migratedStore = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: destinationURL)
        defer { try? coordinator.remove(migratedStore) }
        let ctx = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        ctx.persistentStoreCoordinator = coordinator
        ctx.performAndWait {
            let req = NSFetchRequest<NSManagedObject>(entityName: "MessageDecryptDTO")
            let rows = (try? ctx.fetch(req)) ?? []
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows.first?.value(forKey: "text") as? String, "preserved-e2ee-plaintext")
        }
    }

    func testForeignCurrentUserLegacyStoreStaysQuarantined() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vj-ios-foreign-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let apiKey = "vj-foreign-\(UUID().uuidString.prefix(8))"
        let suite = "group.ermis.vj.foreign.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let legacyURL = root.appendingPathComponent(apiKey)
        try createLegacyStore(at: legacyURL) { ctx in
            let currentUser = NSEntityDescription.insertNewObject(forEntityName: "CurrentUserDTO", into: ctx)
            let user = NSEntityDescription.insertNewObject(forEntityName: "UserDTO", into: ctx)
            user.setValue("foreign-user-b", forKey: "id")
            user.setValue("proj-1", forKey: "projectId")
            user.setValue(false, forKey: "isOnline")
            user.setValue([String](), forKey: "teams")
            currentUser.setValue(NSSet(object: user), forKey: "users")
        }

        let destFolder = root.appendingPathComponent("users", isDirectory: true)
        try FileManager.default.createDirectory(at: destFolder, withIntermediateDirectories: true)
        let destinationURL = destFolder.appendingPathComponent("ermis.sqlite")

        let factory = makeFactory(apiKey: apiKey, storageFolder: root, scope: .user("user-a"), appGroupSuite: suite)
        try factory.migrateLegacyStoreIfOwned(legacyURL: legacyURL, destinationURL: destinationURL, userId: "user-a")

        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path))
        let markerKey = "ermis_user_store_migration_v1_\(ErmisClientFactory.storageNamespace(apiKey: apiKey, userId: "user-a"))"
        XCTAssertEqual(defaults.string(forKey: markerKey), "quarantined")
    }

    func testMatchingCurrentUserLegacyStoreMigratesWithoutKvcCrash() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vj-ios-match-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let apiKey = "vj-match-\(UUID().uuidString.prefix(8))"
        let userId = "user-matching-owner"
        let suite = "group.ermis.vj.match.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let legacyURL = root.appendingPathComponent(apiKey)
        try createLegacyStore(at: legacyURL) { ctx in
            let currentUser = NSEntityDescription.insertNewObject(forEntityName: "CurrentUserDTO", into: ctx)
            let user = NSEntityDescription.insertNewObject(forEntityName: "UserDTO", into: ctx)
            user.setValue(userId, forKey: "id")
            user.setValue("proj-1", forKey: "projectId")
            user.setValue(false, forKey: "isOnline")
            user.setValue([String](), forKey: "teams")
            currentUser.setValue(NSSet(object: user), forKey: "users")
        }

        let destFolder = root.appendingPathComponent("users", isDirectory: true)
        try FileManager.default.createDirectory(at: destFolder, withIntermediateDirectories: true)
        let destinationURL = destFolder.appendingPathComponent("ermis.sqlite")

        let factory = makeFactory(apiKey: apiKey, storageFolder: root, scope: .user(userId), appGroupSuite: suite)
        try factory.migrateLegacyStoreIfOwned(legacyURL: legacyURL, destinationURL: destinationURL, userId: userId)

        XCTAssertTrue(FileManager.default.fileExists(atPath: destinationURL.path))
        let markerKey = "ermis_user_store_migration_v1_\(ErmisClientFactory.storageNamespace(apiKey: apiKey, userId: userId))"
        XCTAssertEqual(defaults.string(forKey: markerKey), "migrated")
    }

    func testCorruptLegacyStoreDoesNotFallbackContainerToInMemory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vj-ios-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let apiKey = "vj-corrupt-\(UUID().uuidString.prefix(8))"
        let suite = "group.ermis.vj.corrupt.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // Place corrupt non-SQLite bytes at legacyURL to trigger migration failure.
        let legacyURL = root.appendingPathComponent(apiKey)
        try Data("not-a-valid-sqlite-database".utf8).write(to: legacyURL)

        let factory = makeFactory(apiKey: apiKey, storageFolder: root, scope: .user("user-corrupt"), appGroupSuite: suite)
        let container = factory.makeDatabaseContainer()

        let storeURL = try XCTUnwrap(container.persistentStoreDescriptions.first?.url)
        XCTAssertNotEqual(storeURL.path, "/dev/null", "Transient legacy migration failure must NOT downgrade container to .inMemory")
        XCTAssertTrue(storeURL.path.hasSuffix("ermis.sqlite"))
    }
}
