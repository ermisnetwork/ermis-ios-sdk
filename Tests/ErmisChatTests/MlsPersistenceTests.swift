import XCTest
@testable import ErmisChat
import open_mls_ios
import CryptoKit

final class MlsPersistenceTests: XCTestCase {
    final class DeviceIdSecureStore: MlsDeviceIdSecureStoring {
        var values: [UserId: String] = [:]

        func load(userId: UserId) throws -> String? {
            values[userId]
        }

        func save(deviceId: String, userId: UserId) throws {
            values[userId] = deviceId
        }

        func remove(userId: UserId) throws {
            values.removeValue(forKey: userId)
        }
    }

    private struct GroupPair {
        let aliceProvider: Provider
        let alice: Identity
        let aliceGroup: Group
        let bobProvider: Provider
        let bobGroup: Group
    }

    private func makeGroupPair(cid: String) throws -> GroupPair {
        let aliceProvider = Provider()
        let bobProvider = Provider()
        let alice = try Identity(provider: aliceProvider, userId: "alice")
        let bob = try Identity(provider: bobProvider, userId: "bob")
        let aliceGroup = try Group.createWithCid(
            provider: aliceProvider,
            founder: alice,
            cid: cid
        )
        let bundle = try aliceGroup.addMembers(
            provider: aliceProvider,
            sender: alice,
            newMembers: [bob.keyPackage(provider: bobProvider)]
        )
        try aliceGroup.mergePendingCommit(provider: aliceProvider)
        let welcome = try XCTUnwrap(bundle.welcome)
        let bobGroup = try Group.joinWithWelcome(
            provider: bobProvider,
            welcome: welcome,
            ratchetTree: aliceGroup.exportRatchetTree()
        )
        return GroupPair(
            aliceProvider: aliceProvider,
            alice: alice,
            aliceGroup: aliceGroup,
            bobProvider: bobProvider,
            bobGroup: bobGroup
        )
    }

    func testUserScopedStorageNamespaceIsStableAndIsolated() {
        let first = ErmisClientFactory.storageNamespace(apiKey: "api", userId: "alice")
        XCTAssertEqual(first, ErmisClientFactory.storageNamespace(apiKey: "api", userId: "alice"))
        XCTAssertNotEqual(first, ErmisClientFactory.storageNamespace(apiKey: "api", userId: "bob"))
        XCTAssertNotEqual(first, ErmisClientFactory.storageNamespace(apiKey: "other", userId: "alice"))
    }

    func testEnvironmentKeychainAndPreferencesDoNotImportDefaultDevice() throws {
        let user = "scope-test-\(UUID().uuidString)"
        let suite = "scope-preferences-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let scopeA = "test-A-\(UUID().uuidString)", scopeB = "test-B-\(UUID().uuidString)"
        let keychain = [MlsDeviceIdKeychainStore(), MlsDeviceIdKeychainStore(storageNamespace: scopeA), MlsDeviceIdKeychainStore(storageNamespace: scopeB)]
        defer { defaults.removePersistentDomain(forName: suite); for store in keychain { try? store.remove(userId: user) } }
        try keychain[0].save(deviceId: "production-device", userId: user)
        defaults.set([user: "production-device"], forKey: MlsDeviceIdStore.deviceIdKey)
        let a = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, storageNamespace: scopeA)
        let b = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, storageNamespace: scopeB)
        let idA = try XCTUnwrap(a.canonicalDeviceId(for: user))
        let idB = try XCTUnwrap(b.canonicalDeviceId(for: user))
        XCTAssertNotEqual(idA, idB); XCTAssertNotEqual(idA, "production-device")
        XCTAssertEqual(try keychain[0].load(userId: user), "production-device")
        XCTAssertEqual(defaults.dictionary(forKey: MlsDeviceIdStore.deviceIdKey) as? [String: String], [user: "production-device"])
        defaults.removePersistentDomain(forName: suite)
        XCTAssertEqual(MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, storageNamespace: scopeA).canonicalDeviceId(for: user), idA)
    }

    func testExplicitEnvironmentProviderDoesNotMigrateLegacySigner() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "scope-provider-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        func store() -> MlsDeviceIdStore { MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: DeviceIdSecureStore()) }
        let original = MlsClient(storageFolderURL: root.appendingPathComponent("original"), deviceIdStore: store(), userDefaults: defaults)
        try original.setup(with: "alice")
        let signer = try XCTUnwrap(original.identity).signaturePublicKey()
        let device = original.currentDeviceId
        try original.reset()
        let scoped = MlsClient(storageFolderURL: root.appendingPathComponent("clone"), legacyStorageFolderURLs: [root.appendingPathComponent("original")], deviceIdStore: store(), userDefaults: defaults, importLegacyStorage: false)
        try scoped.setup(with: "alice")
        XCTAssertNotEqual(try XCTUnwrap(scoped.identity).signaturePublicKey(), signer)
        XCTAssertNotEqual(scoped.currentDeviceId, device)
        try scoped.reset()
        try original.setup(with: "alice")
        XCTAssertEqual(try XCTUnwrap(original.identity).signaturePublicKey(), signer)
        XCTAssertEqual(original.currentDeviceId, device)
        let unavailable = MlsClient(storageFolderURL: nil, userDefaults: defaults, importLegacyStorage: false, storageIsolationAvailable: false)
        XCTAssertThrowsError(try unavailable.setup(with: "alice"))
        XCTAssertNil(unavailable.identity)
    }

    func testMlsResetPreservesProviderAndDeviceIdentity() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ermis-mls-reset-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "io.ermis.tests.mls-reset.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let secureStore = DeviceIdSecureStore()
        let deviceIdStore = MlsDeviceIdStore(
            defaults: defaults,
            legacyDefaults: defaults,
            secureStore: secureStore
        )
        let client = MlsClient(storageFolderURL: root, deviceIdStore: deviceIdStore)
        try client.setup(with: "alice")
        let originalDeviceId = try XCTUnwrap(client.currentDeviceId)
        XCTAssertNotNil(client.identity)
        let providerFiles = try FileManager.default.contentsOfDirectory(
            at: root.appendingPathComponent("mls"),
            includingPropertiesForKeys: nil
        )
        XCTAssertTrue(providerFiles.contains(where: { $0.pathExtension == "db" }))

        try client.reset()
        try client.setup(with: "alice")

        XCTAssertEqual(client.currentDeviceId, originalDeviceId)
        XCTAssertNotNil(client.identity)
    }

    func testProviderBindingRestoresDeviceAfterPreferencesAndKeychainLoss() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "mls-binding-loss-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let secure = DeviceIdSecureStore()
        let store = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: secure)
        let first = MlsClient(storageFolderURL: root, deviceIdStore: store, userDefaults: defaults)
        try first.setup(with: "alice")
        let id = try XCTUnwrap(first.currentDeviceId)
        let signer = try XCTUnwrap(first.identity).signaturePublicKey()
        let package = try XCTUnwrap(first.getKeyPackage())
        try first.reset()
        defaults.removePersistentDomain(forName: suite)
        secure.values.removeAll()
        let second = MlsClient(storageFolderURL: root, deviceIdStore: store, userDefaults: defaults)
        try second.setup(with: "alice")
        XCTAssertEqual(second.currentDeviceId, id)
        XCTAssertEqual(try XCTUnwrap(second.identity).signaturePublicKey(), signer)
        XCTAssertFalse(package.isEmpty)
    }

    func testFreshProviderDoesNotReuseKeychainOnlyDeviceId() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "mls-binding-reinstall-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let secure = DeviceIdSecureStore()
        let store = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: secure)
        let first = MlsClient(storageFolderURL: root.appendingPathComponent("old"), deviceIdStore: store, userDefaults: defaults)
        try first.setup(with: "alice")
        let id = first.currentDeviceId
        let signer = try XCTUnwrap(first.identity).signaturePublicKey()
        try first.reset()
        let second = MlsClient(storageFolderURL: root.appendingPathComponent("new"), deviceIdStore: store, userDefaults: defaults)
        try second.setup(with: "alice")
        XCTAssertNotEqual(second.currentDeviceId, id)
        XCTAssertNotEqual(try XCTUnwrap(second.identity).signaturePublicKey(), signer)
    }

    func testGeneratedKeyPackageSurvivesProviderResetAndJoinsWelcome() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ermis-kp-reopen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "io.ermis.tests.kp-reopen.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let deviceStore = MlsDeviceIdStore(
            defaults: defaults, legacyDefaults: defaults, secureStore: DeviceIdSecureStore()
        )
        let receiver = MlsClient(storageFolderURL: root, deviceIdStore: deviceStore, userDefaults: defaults)
        try receiver.setup(with: "receiver")
        let deviceId = try XCTUnwrap(receiver.currentDeviceId)
        let uploadedBytes = try XCTUnwrap(receiver.getKeyPackage())
        try receiver.reset()
        try receiver.setup(with: "receiver")
        XCTAssertEqual(receiver.currentDeviceId, deviceId)

        let senderProvider = Provider()
        let sender = try Identity(provider: senderProvider, userId: "sender")
        let cid = "messaging:kp-reopen"
        let senderGroup = try Group.createWithCid(provider: senderProvider, founder: sender, cid: cid)
        let bundle = try senderGroup.addMembers(
            provider: senderProvider, sender: sender,
            newMembers: [try KeyPackage.fromBytes(data: uploadedBytes)]
        )
        try senderGroup.mergePendingCommit(provider: senderProvider)
        let receiverGroup = try receiver.joinWithWelcome(
            cid: cid, welcome: XCTUnwrap(bundle.welcome), ratchetTree: senderGroup.exportRatchetTree()
        )
        XCTAssertEqual(receiverGroup.epoch(), senderGroup.epoch())
        let ciphertext = try senderGroup.createMessage(
            provider: senderProvider, sender: sender, plaintext: Data("persisted-key".utf8)
        )
        let processed = try receiverGroup.processMessageDeferred(
            provider: XCTUnwrap(receiver.provider), msg: ciphertext
        )
        XCTAssertEqual(processed.content, Data("persisted-key".utf8))
    }

    func testIsolatedExternalRecoveryPreservesOriginalGroupAndReopensSelectedProvider() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ermis-isolated-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "io.ermis.tests.isolated.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let secureStore = DeviceIdSecureStore()
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: secureStore)
        var client = MlsClient(storageFolderURL: root, deviceIdStore: deviceStore, userDefaults: defaults)
        try client.setup(with: "receiver")
        let original = try XCTUnwrap(client.provider)
        let senderProvider = Provider()
        let sender = try Identity(provider: senderProvider, userId: "sender")
        let cid = "messaging:project:isolated"
        let group = try Group.createWithCid(provider: senderProvider, founder: sender, cid: cid)
        let add = try group.addMembers(provider: senderProvider, sender: sender,
            newMembers: [KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))])
        try group.mergePendingCommit(provider: senderProvider)
        _ = try client.joinWithWelcome(cid: cid, welcome: XCTUnwrap(add.welcome), ratchetTree: group.exportRatchetTree())
        _ = try group.selfUpdate(provider: senderProvider, sender: sender)
        try group.mergePendingCommit(provider: senderProvider)
        let info = try group.exportGroupInfo(provider: senderProvider, sender: sender, withRatchetTree: true)
        let result = try client.externalJoinIsolated(cid: cid, generation: 0, groupInfo: info, expectedGroupId: nil)
        XCTAssertEqual(try Group.loadFromStorage(provider: original, cid: cid).epoch(), 1)
        XCTAssertNil(client.loadGenerationMarker(cid: cid)?.providerPath)
        var pending = try XCTUnwrap(client.loadPendingGenerationJoin(cid: cid))
        XCTAssertNotNil(pending.providerPath)
        try client.assertExternalJoinCandidateCurrent(cid: cid)
        let inlineGI = try client.exportGroupInfo(of: result.group)
        let nextProvider = Provider(), nextIdentity = try Identity(provider: nextProvider, userId: "next-device")
        let next = try joinExternal(provider: nextProvider, identity: nextIdentity, groupInfo: inlineGI, ratchetTree: nil)
        XCTAssertEqual(next.group.epoch(), result.group.epoch() + 1)
        XCTAssertEqual(try client.loadGroup(with: cid).epoch(), 1, "candidate is not live before its receipt")
        XCTAssertFalse(try client.exportGroupInfo(of: result.group).isEmpty, "same GroupId uses its isolated provider")
        pending.externalJoinBody = try JSONSerialization.data(withJSONObject: ["commit": result.commit.base64EncodedString(), "group_info": inlineGI.base64EncodedString(), "operation_id": UUID().uuidString.lowercased()])
        try client.savePendingGenerationJoin(pending)
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("ermis_mls_generation") { defaults.removeObject(forKey: key) }
        try client.reset()
        client = MlsClient(storageFolderURL: root, deviceIdStore: deviceStore, userDefaults: defaults)
        try client.setup(with: "receiver")
        XCTAssertEqual(client.loadPendingGenerationJoin(cid: cid), pending, "exact candidate survives without UserDefaults cache")
        let restoredCandidate = try XCTUnwrap(client.resumeExternalJoinCandidate(cid: cid))
        try client.activateExternalJoinCandidate(cid: cid, expected: pending, group: restoredCandidate.group)
        try client.activateExternalJoinCandidate(cid: cid, expected: pending, group: restoredCandidate.group)
        try client.finishExternalJoinCandidate(cid: cid, expected: pending)
        XCTAssertEqual(try client.loadGroup(with: cid).epoch(), 3)
        XCTAssertFalse(try client.exportGroupInfo(of: result.group).isEmpty)
        XCTAssertEqual(try Group.loadFromStorage(provider: original, cid: cid).epoch(), 1)
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("ermis_mls_generation") { defaults.removeObject(forKey: key) }
        // Reopening a private fixture store requires releasing its current owner.
        try client.reset()
        let resumed = MlsClient(storageFolderURL: root, deviceIdStore: deviceStore, userDefaults: defaults)
        try resumed.setup(with: "receiver")
        XCTAssertEqual(try resumed.loadGroup(with: cid).epoch(), 3)
    }

    func testReinviteWelcomeReplacesDeletedLegacyIsolatedProvider() throws {
        let client = try makeCheckpointBackedClient(userId: "receiver")
        let provider = Provider()
        let sender = try Identity(provider: provider, userId: "sender")
        let cid = "team:project:legacy-reinvite"
        let group = try Group.createWithCid(provider: provider, founder: sender, cid: cid)
        let info = try group.exportGroupInfo(provider: provider, sender: sender, withRatchetTree: true)
        let isolated = try client.externalJoinIsolated(cid: cid, generation: 0, groupInfo: info, expectedGroupId: group.groupId())
        let pending = try XCTUnwrap(client.loadPendingGenerationJoin(cid: cid))
        try client.activateExternalJoinCandidate(cid: cid, expected: pending, group: isolated.group)
        try client.finishExternalJoinCandidate(cid: cid, expected: pending)
        let legacyMarker = try XCTUnwrap(client.loadGenerationMarker(cid: cid))
        XCTAssertNotNil(legacyMarker.providerPath)
        try client.deleteGroup(cid: cid)
        XCTAssertEqual(client.loadGenerationMarker(cid: cid)?.status, "retired")
        XCTAssertThrowsError(try client.loadGroup(with: cid))
        // Reproduce the persisted pointer left by a pre-fix build after native deletion.
        try client.saveGenerationMarker(legacyMarker)

        _ = try group.selfUpdate(provider: provider, sender: sender)
        try group.mergePendingCommit(provider: provider)
        let otherProvider = Provider()
        let other = try Identity(provider: otherProvider, userId: "other-device")
        let otherAdd = try group.addMembers(provider: provider, sender: sender,
            newMembers: [other.keyPackage(provider: otherProvider)])
        try group.mergePendingCommit(provider: provider)
        XCTAssertThrowsError(try client.joinWithWelcome(cid: cid, welcome: XCTUnwrap(otherAdd.welcome),
            ratchetTree: group.exportRatchetTree(), expectedEpoch: group.epoch())) { error in
            guard let mlsError = error as? MlsError, case .NoMatchingKeyPackage = mlsError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertFalse(try client.hasPreparedLegacyWelcome(cid: cid), "A missing local key must not fence fallback")

        let add = try group.addMembers(provider: provider, sender: sender,
            newMembers: [KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))])
        try group.mergePendingCommit(provider: provider)
        let welcome = try XCTUnwrap(add.welcome)
        let joined = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: group.exportRatchetTree(),
                                                expectedEpoch: group.epoch())
        XCTAssertThrowsError(try client.loadGroup(with: cid), "Prepared MLS state is private before its anchor")
        XCTAssertTrue(try client.hasPreparedLegacyWelcome(cid: cid))

        // Model process loss after native consumed the KeyPackage and persisted the group.
        try client.reset()
        try client.setup(with: "receiver")
        XCTAssertThrowsError(try client.joinWithWelcome(cid: cid, welcome: Data([0]),
            ratchetTree: group.exportRatchetTree(), expectedEpoch: group.epoch()))
        let retained = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: group.exportRatchetTree(),
                                                   expectedEpoch: group.epoch())
        XCTAssertEqual(retained.epoch(), joined.epoch())
        XCTAssertThrowsError(try client.externalJoinIsolated(cid: cid, generation: 0,
            groupInfo: info, expectedGroupId: group.groupId()))
        try client.finishLegacyWelcomeActivation(cid: cid, welcome: welcome, epoch: retained.epoch())
        XCTAssertFalse(try client.hasPreparedLegacyWelcome(cid: cid))

        XCTAssertEqual(try client.loadGroup(with: cid).epoch(), group.epoch())
        XCTAssertNil(client.loadGenerationMarker(cid: cid)?.providerPath)
        let message = Data("fresh membership".utf8)
        let ciphertext = try group.createMessage(provider: provider, sender: sender, plaintext: message)
        let receiver = try client.loadGroup(with: cid)
        XCTAssertEqual(receiver.groupId(), joined.groupId())
        XCTAssertEqual(try receiver.processMessageDeferred(provider: XCTUnwrap(client.provider), msg: ciphertext).content, message)

        let indices = group.membersByUserId(userId: "receiver").map(\.index)
        XCTAssertFalse(indices.isEmpty)
        _ = try group.removeMembers(provider: provider, sender: sender, memberIndices: indices)
        try group.mergePendingCommit(provider: provider)
        let excluded = try group.createMessage(provider: provider, sender: sender, plaintext: Data("while removed".utf8))
        try client.deleteGroup(cid: cid)
        let nextAdd = try group.addMembers(provider: provider, sender: sender,
            newMembers: [KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))])
        try group.mergePendingCommit(provider: provider)
        let nextWelcome = try XCTUnwrap(nextAdd.welcome)
        let second = try client.joinWithWelcome(cid: cid, welcome: nextWelcome, ratchetTree: group.exportRatchetTree(),
                                                 expectedEpoch: group.epoch())
        try client.finishLegacyWelcomeActivation(cid: cid, welcome: nextWelcome, epoch: second.epoch())
        let current = try client.loadGroup(with: cid)
        XCTAssertEqual(current.epoch(), group.epoch())
        XCTAssertThrowsError(try current.processMessageDeferred(provider: XCTUnwrap(client.provider), msg: excluded))
        let next = try group.createMessage(provider: provider, sender: sender, plaintext: message)
        XCTAssertEqual(try current.processMessageDeferred(provider: XCTUnwrap(client.provider), msg: next).content, message)
    }

    func testIsolatedCandidateCannotOverwriteInterveningActiveEpoch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ermis-isolated-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "io.ermis.tests.isolated.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let secureStore = DeviceIdSecureStore()
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: secureStore)
        let client = MlsClient(storageFolderURL: root, deviceIdStore: deviceStore, userDefaults: defaults)
        try client.setup(with: "receiver")
        let original = try XCTUnwrap(client.provider)
        let senderProvider = Provider()
        let sender = try Identity(provider: senderProvider, userId: "sender")
        let cid = "messaging:project:isolated"
        let group = try Group.createWithCid(provider: senderProvider, founder: sender, cid: cid)
        let add = try group.addMembers(provider: senderProvider, sender: sender,
            newMembers: [KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))])
        try group.mergePendingCommit(provider: senderProvider)
        _ = try client.joinWithWelcome(cid: cid, welcome: XCTUnwrap(add.welcome), ratchetTree: group.exportRatchetTree())
        _ = try group.selfUpdate(provider: senderProvider, sender: sender)
        try group.mergePendingCommit(provider: senderProvider)
        let info = try group.exportGroupInfo(provider: senderProvider, sender: sender, withRatchetTree: true)
        let result = try client.externalJoinIsolated(cid: cid, generation: 0, groupInfo: info, expectedGroupId: nil)
        XCTAssertEqual(try Group.loadFromStorage(provider: original, cid: cid).epoch(), 1)
        XCTAssertNil(client.loadGenerationMarker(cid: cid)?.providerPath)
        let active = try Group.loadFromStorage(provider: original, cid: cid)
        _ = try active.selfUpdate(provider: original, sender: XCTUnwrap(client.identity))
        try active.mergePendingCommit(provider: original)
        XCTAssertThrowsError(try client.assertExternalJoinCandidateCurrent(cid: cid))
        XCTAssertNotNil(client.loadPendingGenerationJoin(cid: cid))
        XCTAssertEqual(try Group.loadFromStorage(provider: original, cid: cid).epoch(), 2)
        XCTAssertFalse(try client.exportGroupInfo(of: result.group).isEmpty)
    }

    func testRecoveryCheckpointReadbackAndCorruptMarkerFailClosed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ermis-recovery-record-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "io.ermis.tests.recovery-record.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        let client = MlsClient(storageFolderURL: root, userDefaults: defaults)
        try client.setup(with: "checkpoint-user")
        let body = Data("exact durable request body".utf8)
        try client.writeRecoveryCheckpoint(body, key: "publication-fixture")
        XCTAssertEqual(try client.readRecoveryCheckpoint(key: "publication-fixture"), body)
        let key = "ermis_mls_generation_join_v1:" + SHA256.hash(data: Data("checkpoint-user".utf8)).map { String(format: "%02x", $0) }.joined() + ":team:corrupt"
        try client.writeRecoveryCheckpoint(Data("broken JSON".utf8), key: key)
        XCTAssertEqual(client.loadPendingGenerationJoin(cid: "team:corrupt")?.status, "checkpoint_corrupt")
        XCTAssertEqual(try client.readRecoveryCheckpoint(key: key), Data("broken JSON".utf8))
    }

    func testKeyPackageBatchRejectsUnavailableProviderAndInvalidCount() throws {
        let client = MlsClient()
        XCTAssertThrowsError(try client.getKeyPackage(count: 1))
        // Validate before any UInt32 conversion or native allocation.
        XCTAssertThrowsError(try client.getKeyPackage(count: -1))
        XCTAssertThrowsError(try client.getKeyPackage(count: 0))
        XCTAssertThrowsError(try client.getKeyPackage(count: 101))
    }

    func testExplicitMlsPurgeDeletesProviderAndUserDeviceId() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ermis-mls-purge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "io.ermis.tests.mls-purge.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let secureStore = DeviceIdSecureStore()
        let deviceIdStore = MlsDeviceIdStore(
            defaults: defaults,
            legacyDefaults: defaults,
            secureStore: secureStore
        )
        let client = MlsClient(storageFolderURL: root, deviceIdStore: deviceIdStore)
        try client.setup(with: "alice")
        XCTAssertNotNil(client.currentDeviceId)
        try client.writeRecoveryCheckpoint(Data("purge-only".utf8), key: "purge-fixture")

        try client.purgeCurrentUserData()
        try client.setup(with: "alice")
        XCTAssertNil(try client.readRecoveryCheckpoint(key: "purge-fixture"))
        try client.purgeCurrentUserData()

        let deviceIds = defaults.dictionary(forKey: MlsClient.deviceIdKey) as? [String: String]
        XCTAssertNil(deviceIds?["alice"])
        XCTAssertNil(secureStore.values["alice"])
        let files = try FileManager.default.contentsOfDirectory(
            at: root.appendingPathComponent("mls"),
            includingPropertiesForKeys: nil
        )
        XCTAssertFalse(files.contains(where: { $0.pathExtension == "db" }))
    }

    func testNoMatchingWelcomeIsTypedAndDoesNotDeleteExistingGroupForRetry() throws {
        let client = try makeCheckpointBackedClient(userId: "local-user")
        let provider = try XCTUnwrap(client.provider)
        let identity = try XCTUnwrap(client.identity)
        let cid = "team:typed-welcome"
        _ = try Group.createWithCid(provider: provider, founder: identity, cid: cid)

        let senderProvider = Provider()
        let targetProvider = Provider()
        let sender = try Identity(provider: senderProvider, userId: "sender")
        let target = try Identity(provider: targetProvider, userId: "other-device")
        let senderGroup = try Group.createWithCid(
            provider: senderProvider,
            founder: sender,
            cid: cid
        )
        let bundle = try senderGroup.addMembers(
            provider: senderProvider,
            sender: sender,
            newMembers: [target.keyPackage(provider: targetProvider)]
        )
        try senderGroup.mergePendingCommit(provider: senderProvider)

        XCTAssertThrowsError(
            try client.joinWithWelcome(
                cid: cid,
                welcome: try XCTUnwrap(bundle.welcome),
                ratchetTree: senderGroup.exportRatchetTree()
            )
        ) { error in
            guard let mlsError = error as? MlsError,
                  case .NoMatchingKeyPackage = mlsError else {
                return XCTFail("Expected typed NoMatchingKeyPackage, received \(error)")
            }
        }
        XCTAssertTrue(client.isGroupLoaded(cid: cid))
    }

    func testOwnRealtimeEchoSkipsDecryptOnlyWhenPlaintextIsAlreadyCached() {
        XCTAssertTrue(
            E2eRepository.shouldSkipRealtimeDecrypt(
                isSentByCurrentUser: true,
                hasCachedPlaintext: true
            )
        )
        XCTAssertFalse(
            E2eRepository.shouldSkipRealtimeDecrypt(
                isSentByCurrentUser: true,
                hasCachedPlaintext: false
            )
        )
        XCTAssertFalse(
            E2eRepository.shouldSkipRealtimeDecrypt(
                isSentByCurrentUser: false,
                hasCachedPlaintext: true
            )
        )
    }

    func testThreeSequentialApplicationMessagesSurviveSaveAndReload() throws {
        let cid = "team:project:sequential-message-persistence"
        let pair = try makeGroupPair(cid: cid)
        var ciphertexts: [Data] = []

        for index in 1...3 {
            let senderGroup = try Group.loadFromStorage(provider: pair.aliceProvider, cid: cid)
            let plaintext = Data("message-\(index)".utf8)
            let ciphertext = try senderGroup.createMessage(
                provider: pair.aliceProvider,
                sender: pair.alice,
                plaintext: plaintext
            )
            try senderGroup.saveState(provider: pair.aliceProvider)
            ciphertexts.append(ciphertext)
        }

        for (offset, ciphertext) in ciphertexts.enumerated() {
            let receiverGroup = try Group.loadFromStorage(provider: pair.bobProvider, cid: cid)
            let processed = try receiverGroup.processMessage(
                provider: pair.bobProvider,
                msg: ciphertext
            )
            XCTAssertEqual(processed.content, Data("message-\(offset + 1)".utf8))
            try receiverGroup.saveState(provider: pair.bobProvider)
        }
    }

    func testRetainedMemberReadsAcrossTenAddRemoveCyclesWithoutPin() throws {
        let pair = try makeGroupPair(cid: "team:project:membership-churn-no-pin")
        let client = MlsClient()
        client.provider = pair.bobProvider
        func receive(_ text: String) throws {
            let ciphertext = try pair.aliceGroup.createMessage(
                provider: pair.aliceProvider, sender: pair.alice, plaintext: Data(text.utf8))
            let message = try pair.bobGroup.processMessage(provider: pair.bobProvider, msg: ciphertext)
            XCTAssertEqual(message.content, Data(text.utf8))
            try client.saveState(of: pair.bobGroup)
        }
        for cycle in 0..<10 {
            try receive("before-\(cycle)")
            let guestProvider = Provider()
            let guest = try Identity(provider: guestProvider, userId: "guest-\(cycle)")
            let add = try pair.aliceGroup.addMembers(provider: pair.aliceProvider,
                sender: pair.alice, newMembers: [guest.keyPackage(provider: guestProvider)])
            try pair.aliceGroup.mergePendingCommit(provider: pair.aliceProvider)
            _ = try client.processProtocolMessage(data: add.commit, in: pair.bobGroup)
            try client.saveState(of: pair.bobGroup)
            try receive("after-add-\(cycle)")
            let index = try XCTUnwrap(pair.aliceGroup.members().first { $0.userId == "guest-\(cycle)" }?.index)
            let remove = try pair.aliceGroup.removeMembers(provider: pair.aliceProvider,
                sender: pair.alice, memberIndices: [index])
            try pair.aliceGroup.mergePendingCommit(provider: pair.aliceProvider)
            _ = try client.processProtocolMessage(data: remove.commit, in: pair.bobGroup)
            try client.saveState(of: pair.bobGroup)
            try receive("after-remove-\(cycle)")
            XCTAssertEqual(pair.aliceGroup.epoch(), pair.bobGroup.epoch())
        }
    }

    func testEvictedRetainedGroupIsNotSendReady() throws {
        let cid = "team:project:evicted-retained-group"
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ermis-evicted-group-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "io.ermis.tests.evicted-group.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MlsDeviceIdStore(
            defaults: defaults, legacyDefaults: defaults, secureStore: DeviceIdSecureStore()
        )
        let client = MlsClient(storageFolderURL: root, deviceIdStore: store, userDefaults: defaults)
        try client.setup(with: "bob")
        let aliceProvider = Provider()
        let alice = try Identity(provider: aliceProvider, userId: "alice")
        let aliceGroup = try Group.createWithCid(provider: aliceProvider, founder: alice, cid: cid)
        let added = try aliceGroup.addMembers(
            provider: aliceProvider, sender: alice,
            newMembers: [KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))]
        )
        try aliceGroup.mergePendingCommit(provider: aliceProvider)
        let bobGroup = try client.joinWithWelcome(
            cid: cid, welcome: XCTUnwrap(added.welcome), ratchetTree: aliceGroup.exportRatchetTree()
        )
        XCTAssertTrue(client.isGroupLoaded(cid: cid))
        XCTAssertFalse(client.hasNonOperationalGroup(cid: cid))

        let bobIndex = try XCTUnwrap(aliceGroup.members().first { $0.userId == "bob" }?.index)
        let removal = try aliceGroup.removeMembers(
            provider: aliceProvider,
            sender: alice,
            memberIndices: [bobIndex]
        )
        try aliceGroup.mergePendingCommit(provider: aliceProvider)
        _ = try client.processProtocolMessage(data: removal.commit, in: bobGroup)
        try client.saveState(of: bobGroup)

        XCTAssertTrue(client.isGroupLoaded(cid: cid))
        XCTAssertTrue(client.hasNonOperationalGroup(cid: cid))
        XCTAssertFalse(try client.loadGroup(with: cid).isOperational())
    }

    func testDisplayPreviewWithoutScopeCannotConsumeOlderRatchetKeys() throws {
        let cid = "team:project:preview-before-backlog"
        let pair = try makeGroupPair(cid: cid)
        let ciphertexts = try (0..<60).map { index in
            try pair.aliceGroup.createMessage(provider: pair.aliceProvider, sender: pair.alice,
                plaintext: Data("{\"text\":\"preview-\(index)\"}".utf8))
        }
        let database = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !database.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)
        let base = try XCTUnwrap(URL(string: "https://example.invalid"))
        let encoder = DefaultRequestEncoder(baseURL: base, authURL: base, stickerURL: base, apiKey: APIKey("fixture"))
        let decoder = DefaultRequestDecoder()
        let configuration = URLSessionConfiguration.ephemeral
        let api = APIClient(sessionConfiguration: configuration, requestEncoder: encoder, requestDecoder: decoder,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: encoder, decoder: decoder,
                sessionConfiguration: configuration)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: configuration)))
        let client = MlsClient()
        client.provider = pair.bobProvider
        client.userId = "bob"
        let repository = E2eRepository(database: database,
            eventNotificationCenter: EventNotificationCenter(database: database), mlsClient: client, apiClient: api)
        let completion = expectation(description: "Unknown scope leaves display ciphertext pending")
        repository.decryptMessagePayload(messageId: "preview-59", encryptedData: ciphertexts[59],
            cid: try ChannelId(cid: cid)) { result in
                if case .success = result { XCTFail("A display preview cannot bypass ordered scope replay") }
                completion.fulfill()
            }
        wait(for: [completion], timeout: 5)
        for (index, ciphertext) in ciphertexts.enumerated() {
            let receiver = try Group.loadFromStorage(provider: pair.bobProvider, cid: cid)
            let result = try receiver.processMessage(provider: pair.bobProvider, msg: ciphertext)
            XCTAssertEqual(result.content, Data("{\"text\":\"preview-\(index)\"}".utf8))
            try receiver.saveState(provider: pair.bobProvider)
        }
        withExtendedLifetime(repository) {}
    }

    func testAadRoundTripAndPersistedReplayClassification() throws {
        let cid = "team:project:aad-test"
        let pair = try makeGroupPair(cid: cid)
        let plaintext = Data("hello".utf8)
        let aad = Data("authenticated-metadata".utf8)
        let ciphertext = try pair.aliceGroup.createMessageWithAad(
            provider: pair.aliceProvider,
            sender: pair.alice,
            plaintext: plaintext,
            aad: aad
        )

        let processed = try pair.bobGroup.processMessage(
            provider: pair.bobProvider,
            msg: ciphertext
        )
        XCTAssertEqual(processed.content, plaintext)
        XCTAssertEqual(processed.aad, aad)
        try pair.bobGroup.saveState(provider: pair.bobProvider)

        let reloaded = try Group.loadFromStorage(provider: pair.bobProvider, cid: cid)
        XCTAssertThrowsError(try reloaded.processMessage(provider: pair.bobProvider, msg: ciphertext)) {
            guard case MlsError.MessageAlreadyConsumed = $0 else {
                return XCTFail("Expected MessageAlreadyConsumed, got \($0)")
            }
        }
    }

    func testCrashAfterPlaintextBeforeProviderSaveReprocessesAndPersistsReceiverState() throws {
        let cid = "team:project:plaintext-before-provider-save"
        let pair = try makeGroupPair(cid: cid)
        let plaintext = Data("crash-recovery".utf8)
        let ciphertext = try pair.aliceGroup.createMessage(
            provider: pair.aliceProvider,
            sender: pair.alice,
            plaintext: plaintext
        )
        try pair.aliceGroup.saveState(provider: pair.aliceProvider)

        // First attempt represents plaintext already committed to Core Data. Deliberately do not
        // save this mutated Group, as if the process stopped immediately before provider save.
        let firstAttempt = try Group.loadFromStorage(provider: pair.bobProvider, cid: cid)
        XCTAssertEqual(
            try firstAttempt.processMessageDeferred(provider: pair.bobProvider, msg: ciphertext).content,
            plaintext
        )

        // Relaunch reloads the last durable provider state, so the exact raw inbox event can be
        // processed again and the receiver ratchet can now be persisted.
        let replay = try Group.loadFromStorage(provider: pair.bobProvider, cid: cid)
        XCTAssertEqual(
            try replay.processMessageDeferred(provider: pair.bobProvider, msg: ciphertext).content,
            plaintext
        )
        try replay.saveState(provider: pair.bobProvider)

        let persisted = try Group.loadFromStorage(provider: pair.bobProvider, cid: cid)
        XCTAssertThrowsError(try persisted.processMessage(provider: pair.bobProvider, msg: ciphertext)) {
            guard case MlsError.MessageAlreadyConsumed = $0 else {
                return XCTFail("Expected persisted receiver state, got \($0)")
            }
        }
    }

    func testConsumedReplayFinalizesOnlyWithExactCiphertextProof() throws {
        let cid = "team:project:consumed-proof"
        let pair = try makeGroupPair(cid: cid)
        let ciphertext = try pair.aliceGroup.createMessage(
            provider: pair.aliceProvider,
            sender: pair.alice,
            plaintext: Data("exact-proof".utf8)
        )
        let receiver = try Group.loadFromStorage(provider: pair.bobProvider, cid: cid)
        _ = try receiver.processMessage(provider: pair.bobProvider, msg: ciphertext)
        try receiver.saveState(provider: pair.bobProvider)

        let persisted = try Group.loadFromStorage(provider: pair.bobProvider, cid: cid)
        XCTAssertThrowsError(try persisted.processMessage(provider: pair.bobProvider, msg: ciphertext)) { error in
            let exactHash = Data(SHA256.hash(data: ciphertext))
            XCTAssertTrue(
                E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
                    error: error,
                    cachedCiphertextHash: exactHash,
                    ciphertext: ciphertext
                )
            )
            XCTAssertFalse(
                E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
                    error: error,
                    cachedCiphertextHash: Data(repeating: 0, count: 32),
                    ciphertext: ciphertext
                )
            )
            XCTAssertFalse(
                E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
                    error: error,
                    cachedCiphertextHash: nil,
                    ciphertext: ciphertext
                )
            )
        }
    }

    func testCorruptCiphertextIsNotClassifiedAsConsumed() throws {
        let pair = try makeGroupPair(cid: "team:project:corrupt-test")
        var ciphertext = try pair.aliceGroup.createMessageWithAad(
            provider: pair.aliceProvider,
            sender: pair.alice,
            plaintext: Data("hello".utf8),
            aad: Data("authenticated-metadata".utf8)
        )
        ciphertext[ciphertext.index(before: ciphertext.endIndex)] ^= 0x01

        XCTAssertThrowsError(
            try pair.bobGroup.processMessage(provider: pair.bobProvider, msg: ciphertext)
        ) { error in
            XCTAssertFalse(
                E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
                    error: error,
                    cachedCiphertextHash: Data(SHA256.hash(data: ciphertext)),
                    ciphertext: ciphertext
                )
            )
            guard case MlsError.InvalidMessage = error else {
                return XCTFail("Expected InvalidMessage, got \(error)")
            }
        }
    }

    func testTamperedEnvelopeAADIsRejectedAfterDecrypt() throws {
        let pair = try makeGroupPair(cid: "team:project:aad-envelope-test")
        let originalAAD = try E2eeMessageAADV1(
            cid: "team:project:aad-envelope-test",
            e2eeGroupId: "team:project:aad-envelope-test",
            messageId: "11111111-1111-4111-8111-111111111111",
            forwardCid: "messaging:source",
            forwardMessageId: "22222222-2222-4222-8222-222222222222"
        ).encoded()
        let ciphertext = try pair.aliceGroup.createMessageWithAad(
            provider: pair.aliceProvider,
            sender: pair.alice,
            plaintext: Data("hello".utf8),
            aad: originalAAD
        )
        let processed = try pair.bobGroup.processMessage(
            provider: pair.bobProvider,
            msg: ciphertext
        )
        try E2eeMessageAADV1.verify(processedAAD: processed.aad, expectedAAD: originalAAD)

        let tamperedEnvelopeAAD = try E2eeMessageAADV1(
            cid: "team:project:aad-envelope-test",
            e2eeGroupId: "team:project:aad-envelope-test",
            messageId: "11111111-1111-4111-8111-111111111111",
            forwardCid: "messaging:tampered-source",
            forwardMessageId: "22222222-2222-4222-8222-222222222222"
        ).encoded()
        XCTAssertThrowsError(
            try E2eeMessageAADV1.verify(
                processedAAD: processed.aad,
                expectedAAD: tamperedEnvelopeAAD
            )
        ) {
            guard case E2eeMessageAADError.authenticatedMetadataMismatch = $0 else {
                return XCTFail("Expected authenticatedMetadataMismatch, got \($0)")
            }
        }
    }

    func testCommitProcessingAdvancesExpectedEpochBeforeExplicitSave() throws {
        let cid = "team:project:commit-replay-test"
        let pair = try makeGroupPair(cid: cid)
        let startingEpoch = pair.bobGroup.epoch()
        let commit = try pair.aliceGroup.selfUpdate(
            provider: pair.aliceProvider,
            sender: pair.alice
        )

        let client = MlsClient()
        client.provider = pair.bobProvider
        let processed = try client.processProtocolMessage(data: commit.commit, in: pair.bobGroup)
        guard case .commit(let metadata) = processed else {
            return XCTFail("Expected a typed commit result")
        }
        XCTAssertEqual(metadata.messageEpoch, startingEpoch)
        XCTAssertEqual(metadata.groupEpochBefore, startingEpoch)
        XCTAssertEqual(metadata.groupEpochAfter, startingEpoch + 1)
        XCTAssertEqual(metadata.aad, Data())
        XCTAssertEqual(pair.bobGroup.epoch(), startingEpoch + 1)

        try client.saveState(of: pair.bobGroup)
        let reloaded = try Group.loadFromStorage(provider: pair.bobProvider, cid: cid)
        XCTAssertEqual(reloaded.epoch(), startingEpoch + 1)
    }

    func testContextualAddCommitUsesServerTimeAndSurvivesProviderReload() throws {
        let cid = "team:project:contextual-add-replay"
        let pair = try makeGroupPair(cid: cid)
        let charlieProvider = Provider()
        let charlie = try Identity(provider: charlieProvider, userId: "charlie")
        let add = try pair.aliceGroup.addMembers(
            provider: pair.aliceProvider,
            sender: pair.alice,
            newMembers: [charlie.keyPackage(provider: charlieProvider)]
        )
        let startingEpoch = pair.bobGroup.epoch()
        let client = MlsClient()
        client.provider = pair.bobProvider

        XCTAssertThrowsError(
            try client.processProtocolMessage(
                data: add.commit,
                in: pair.bobGroup,
                serverAcceptedAt: Date.distantFuture
            )
        )

        let reloadedAfterRejectedTime = try Group.loadFromStorage(
            provider: pair.bobProvider,
            cid: cid
        )
        XCTAssertEqual(reloadedAfterRejectedTime.epoch(), startingEpoch)

        let processed = try client.processProtocolMessage(
            data: add.commit,
            in: reloadedAfterRejectedTime,
            serverAcceptedAt: Date()
        )
        guard case .commit(let metadata) = processed else {
            return XCTFail("Expected contextual Add commit")
        }
        XCTAssertEqual(metadata.groupEpochBefore, startingEpoch)
        XCTAssertEqual(metadata.groupEpochAfter, startingEpoch + 1)
        try client.saveState(of: reloadedAfterRejectedTime)

        let persisted = try Group.loadFromStorage(provider: pair.bobProvider, cid: cid)
        XCTAssertEqual(persisted.epoch(), startingEpoch + 1)
    }

    func testTypedApplicationProcessingPreservesPlaintextAndMetadataBeforeExplicitSave() throws {
        let cid = "team:project:typed-application"
        let pair = try makeGroupPair(cid: cid)
        let payload = E2ePayload(text: "typed application", attachments: [], stickerUrl: nil)
        let plaintext = try JSONEncoder().encode(payload)
        let aad = Data("typed-aad".utf8)
        let startingEpoch = pair.bobGroup.epoch()
        let ciphertext = try pair.aliceGroup.createMessageWithAad(
            provider: pair.aliceProvider,
            sender: pair.alice,
            plaintext: plaintext,
            aad: aad
        )
        try pair.aliceGroup.saveState(provider: pair.aliceProvider)

        let client = MlsClient()
        client.provider = pair.bobProvider
        let processed = try client.processApplicationMessage(data: ciphertext, in: pair.bobGroup)
        XCTAssertEqual(processed.plaintext, plaintext)
        XCTAssertEqual(processed.payload, payload)
        XCTAssertEqual(processed.aad, aad)
        XCTAssertEqual(processed.epoch, startingEpoch)
        XCTAssertEqual(processed.senderIndex, 0)
        XCTAssertEqual(processed.resultingGroupEpoch, startingEpoch)

        // Deferred processing leaves the durable receiver ratchet replayable until the caller
        // stores plaintext and explicitly saves the mutated group state.
        let replay = try Group.loadFromStorage(provider: pair.bobProvider, cid: cid)
        XCTAssertEqual(
            try client.processApplicationMessage(data: ciphertext, in: replay).plaintext,
            plaintext
        )
        try client.saveState(of: replay)
    }

    func testTypedProposalReportsBindingPersistenceWithoutEnablingBellboyProposalFlow() throws {
        let cid = "team:project:typed-proposal"
        let pair = try makeGroupPair(cid: cid)
        let charlieProvider = Provider()
        let charlie = try Identity(provider: charlieProvider, userId: "charlie")
        let proposal = try pair.aliceGroup.proposeAddMember(
            provider: pair.aliceProvider,
            sender: pair.alice,
            newMember: charlie.keyPackage(provider: charlieProvider)
        )
        let startingEpoch = pair.bobGroup.epoch()

        let client = MlsClient()
        client.provider = pair.bobProvider
        let processed = try client.processProtocolMessage(data: proposal.bytes, in: pair.bobGroup)
        guard case .proposal(let metadata) = processed else {
            return XCTFail("Expected a typed proposal result")
        }
        XCTAssertEqual(metadata.messageEpoch, startingEpoch)
        XCTAssertEqual(metadata.groupEpochBefore, startingEpoch)
        XCTAssertEqual(metadata.groupEpochAfter, startingEpoch)
        XCTAssertEqual(pair.bobGroup.pendingProposalsCount(), 1)

        // OpenMLS stores a received pending proposal during processMessage. Bellboy has no active
        // standalone-proposal producer; production sync still rejects that reserved wire type.
        let reloaded = try Group.loadFromStorage(provider: pair.bobProvider, cid: cid)
        XCTAssertEqual(reloaded.pendingProposalsCount(), 1)
    }

    func testOutgoingCrashBeforeProviderSaveCanReencryptFromDurableSenderState() throws {
        let cid = "team:project:outgoing-before-provider-save"
        let pair = try makeGroupPair(cid: cid)
        let plaintext = Data("replacement generation".utf8)

        let discardedGeneration = try Group.loadFromStorage(provider: pair.aliceProvider, cid: cid)
        _ = try discardedGeneration.createMessage(
            provider: pair.aliceProvider,
            sender: pair.alice,
            plaintext: plaintext
        )
        // Simulate termination before the sender group is explicitly stored.

        let replacementGeneration = try Group.loadFromStorage(provider: pair.aliceProvider, cid: cid)
        let replacementCiphertext = try replacementGeneration.createMessage(
            provider: pair.aliceProvider,
            sender: pair.alice,
            plaintext: plaintext
        )
        try replacementGeneration.saveState(provider: pair.aliceProvider)

        let processed = try pair.bobGroup.processMessage(
            provider: pair.bobProvider,
            msg: replacementCiphertext
        )
        XCTAssertEqual(processed.content, plaintext)
    }

    func testOutgoingCrashAfterProviderSaveBeforeIntentCanSendLaterGeneration() throws {
        let cid = "team:project:outgoing-after-provider-save"
        let pair = try makeGroupPair(cid: cid)

        let abandonedGeneration = try Group.loadFromStorage(provider: pair.aliceProvider, cid: cid)
        _ = try abandonedGeneration.createMessage(
            provider: pair.aliceProvider,
            sender: pair.alice,
            plaintext: Data("not posted".utf8)
        )
        try abandonedGeneration.saveState(provider: pair.aliceProvider)
        // Simulate termination before the exact ciphertext is committed to Core Data. The next
        // launch must create a later sender generation; it must never POST unknown bytes.

        let replacementGeneration = try Group.loadFromStorage(provider: pair.aliceProvider, cid: cid)
        let replacementPlaintext = Data("durable replacement".utf8)
        let replacementCiphertext = try replacementGeneration.createMessage(
            provider: pair.aliceProvider,
            sender: pair.alice,
            plaintext: replacementPlaintext
        )
        try replacementGeneration.saveState(provider: pair.aliceProvider)

        // The receiver can advance over the abandoned sender generation and decrypt the exact
        // replacement intent that will be persisted before POST.
        let processed = try pair.bobGroup.processMessage(
            provider: pair.bobProvider,
            msg: replacementCiphertext
        )
        XCTAssertEqual(processed.content, replacementPlaintext)
    }

    private func makeCheckpointBackedClient(userId: String) throws -> MlsClient {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ermis-checkpoint-fixture-\(UUID().uuidString)")
        let suite = "io.ermis.tests.checkpoint-fixture.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: DeviceIdSecureStore())
        let client = MlsClient(storageFolderURL: root, deviceIdStore: store, userDefaults: defaults)
        try client.setup(with: userId)
        return client
    }

    func testClearPendingProposalCallsProposalApi() throws {
        let client = try makeCheckpointBackedClient(userId: "alice")
        let provider = try XCTUnwrap(client.provider)
        let identity = try XCTUnwrap(client.identity)
        let bobProvider = Provider()
        let bob = try Identity(provider: bobProvider, userId: "bob")
        let cid = try ChannelId(cid: "team:project:proposal-test")
        let group = try Group.createWithCid(
            provider: provider,
            founder: identity,
            cid: cid.rawValue
        )
        _ = try group.proposeAddMember(
            provider: provider,
            sender: identity,
            newMember: bob.keyPackage(provider: bobProvider)
        )
        XCTAssertEqual(group.pendingProposalsCount(), 1)

        try client.clearPendingProposal(in: cid)

        let reloaded = try Group.loadFromStorage(provider: provider, cid: cid.rawValue)
        XCTAssertEqual(reloaded.pendingProposalsCount(), 0)
        XCTAssertFalse(reloaded.hasPendingCommit())
    }

    func testClearPendingProposalsKeepsPendingCommit() throws {
        let client = try makeCheckpointBackedClient(userId: "alice")
        let provider = try XCTUnwrap(client.provider)
        let identity = try XCTUnwrap(client.identity)
        let cid = try ChannelId(cid: "team:project:pending-commit-test")
        let group = try Group.createWithCid(
            provider: provider,
            founder: identity,
            cid: cid.rawValue
        )
        _ = try group.selfUpdate(provider: provider, sender: identity)
        XCTAssertTrue(group.hasPendingCommit())

        try client.clearPendingProposal(in: cid)

        let reloaded = try Group.loadFromStorage(provider: provider, cid: cid.rawValue)
        XCTAssertTrue(reloaded.hasPendingCommit())
        XCTAssertEqual(reloaded.pendingProposalsCount(), 0)
    }

    func testClearPendingCommitKeepsPendingProposals() throws {
        let client = try makeCheckpointBackedClient(userId: "alice")
        let provider = try XCTUnwrap(client.provider)
        let identity = try XCTUnwrap(client.identity)
        let bobProvider = Provider()
        let bob = try Identity(provider: bobProvider, userId: "bob")
        let cid = try ChannelId(cid: "team:project:pending-proposal-test")
        let group = try Group.createWithCid(
            provider: provider,
            founder: identity,
            cid: cid.rawValue
        )
        _ = try group.proposeAddMember(
            provider: provider,
            sender: identity,
            newMember: bob.keyPackage(provider: bobProvider)
        )
        XCTAssertEqual(group.pendingProposalsCount(), 1)

        try client.clearPendingCommit(in: cid)

        let reloaded = try Group.loadFromStorage(provider: provider, cid: cid.rawValue)
        XCTAssertEqual(reloaded.pendingProposalsCount(), 1)
        XCTAssertFalse(reloaded.hasPendingCommit())
    }

    func testAADMatchesWebVectorAndCanonicalUUIDOrder() throws {
        let firstId = "00000000-0000-0000-0000-0000000000ff"
        let secondId = "00000000-0000-0000-0000-000000000001"
        let aad = E2eeMessageAADV1(
            cid: "messaging:dest",
            e2eeGroupId: "messaging:dest",
            messageId: "11111111-1111-4111-8111-111111111111",
            forwardCid: "messaging:source",
            forwardMessageId: "22222222-2222-4222-8222-222222222222",
            forwardParentCid: "team:parent",
            attachmentIds: [firstId, secondId]
        )

        XCTAssertEqual(
            try E2eeMessageAADV1.canonicalAttachmentIds([firstId, secondId]),
            [secondId, firstId]
        )
        XCTAssertEqual(
            SHA256.hash(data: try aad.encoded()).map { String(format: "%02x", $0) }.joined(),
            "10478e38376e07f02e5f7618355d21fa30fe70fe8a826505269705565d910fac"
        )
    }

    func testAADRejectsDuplicateAttachmentIds() {
        let duplicate = "00000000-0000-0000-0000-000000000001"
        XCTAssertThrowsError(
            try E2eeMessageAADV1(
                cid: "messaging:dest",
                e2eeGroupId: "messaging:dest",
                messageId: "11111111-1111-4111-8111-111111111111",
                attachmentIds: [duplicate, duplicate]
            ).encoded()
        ) {
            guard case E2eeMessageAADError.duplicateAttachmentId = $0 else {
                return XCTFail("Expected duplicateAttachmentId, got \($0)")
            }
        }
    }

    func testTextOnlyForwardRequiresAADWithEmptyAttachmentList() throws {
        let aad = E2eeMessageAADV1(
            cid: "messaging:dest",
            e2eeGroupId: "messaging:dest",
            messageId: "11111111-1111-4111-8111-111111111111",
            forwardCid: "messaging:source",
            forwardMessageId: "22222222-2222-4222-8222-222222222222"
        )
        XCTAssertTrue(aad.isRequired)
        XCTAssertFalse(try aad.encoded().isEmpty)
    }

    func testLegacyNoAADLaneRejectsForwardAndAttachmentMetadata() {
        let user = UserRequestBody(id: "user-1", name: nil, imageURL: nil)
        let plainText = MessageRequestBody(id: "message-1", user: user, text: "hello")
        let forward = MessageRequestBody(
            id: "message-2",
            user: user,
            text: "hello",
            forwardCid: "messaging:source",
            forwardMessageId: "source-message"
        )
        let attachment = MessageRequestBody(
            id: "message-3",
            user: user,
            text: "",
            attachments: [MessageAttachmentPayload(type: .file, payload: .dictionary([:]))]
        )

        XCTAssertFalse(plainText.requiresE2eeAuthenticatedSendLane)
        XCTAssertTrue(forward.requiresE2eeAuthenticatedSendLane)
        XCTAssertTrue(attachment.requiresE2eeAuthenticatedSendLane)
    }

    func testConstantTimeAADComparison() {
        XCTAssertTrue(E2eeMessageAADV1.constantTimeEqual(Data([1, 2, 3]), Data([1, 2, 3])))
        XCTAssertFalse(E2eeMessageAADV1.constantTimeEqual(Data([1, 2, 3]), Data([1, 2, 4])))
        XCTAssertFalse(E2eeMessageAADV1.constantTimeEqual(Data([1, 2]), Data([1, 2, 0])))
    }
}
