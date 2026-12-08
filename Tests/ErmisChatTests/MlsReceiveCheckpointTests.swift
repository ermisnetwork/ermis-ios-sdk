import XCTest
import open_mls_ios
@testable import ErmisChat

final class MlsReceiveCheckpointTests: XCTestCase {
    private final class InMemoryDeviceSecureStore: MlsDeviceIdSecureStoring {
        var values: [String: String] = [:]
        func load(userId: String) throws -> String? { values[userId] }
        func save(deviceId: String, userId: String) throws { values[userId] = deviceId }
        func remove(userId: String) throws { values.removeValue(forKey: userId) }
    }

    private func makeClient(userId: String, root: URL) throws -> MlsClient {
        let suiteName = "MlsReceiveCheckpointTests.\(UUID().uuidString)"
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

    func testReceiveRollbackRestoresOpenMlsRatchetAndAllowsCleanRedecrypt() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mls-receive-cp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sender = try makeClient(userId: "sender-a", root: root)
        let receiver = try makeClient(userId: "receiver-b", root: root)
        defer { try? sender.reset(); try? receiver.reset() }

        let cid = "messaging:proj:cp-rollback-\(UUID().uuidString.lowercased())"
        let (senderGroup, receiverGroup) = try establishPairGroup(cid: cid, sender: sender, receiver: receiver)

        let payloads = ["msg-1", "msg-2", "msg-3"].map { Data("{\"text\":\"\($0)\"}".utf8) }
        let ciphertexts = try payloads.map { try sender.encrypt(inputData: $0, in: senderGroup) }

        // Capture pre-batch checkpoint BEFORE mutating/saving receiver OpenMLS state.
        XCTAssertTrue(receiver.captureReceiveCheckpoint(cid: cid, group: receiverGroup))

        // Decrypt all 3 messages and commit OpenMLS SQLite state (consuming all 3 one-time ratchet keys).
        for (idx, ct) in ciphertexts.enumerated() {
            let processed = try receiver.processApplicationMessage(data: ct, in: receiverGroup)
            XCTAssertEqual(processed.payload.text, "msg-\(idx + 1)")
        }
        try receiver.saveState(of: receiverGroup)

        // Confirm that on disk the one-time ratchet keys are now consumed.
        let consumedGroup = try receiver.loadGroup(with: cid)
        XCTAssertThrowsError(try receiver.processApplicationMessage(data: ciphertexts[0], in: consumedGroup))

        // Simulate post-save batch failure -> rollback pre-batch checkpoint.
        XCTAssertTrue(receiver.rollbackReceiveCheckpointIfSafe(cid: cid, group: consumedGroup))

        // Reload group fresh from SQLite and verify all 3 ciphertexts decrypt cleanly!
        let restoredGroup = try receiver.loadGroup(with: cid)
        for (idx, ct) in ciphertexts.enumerated() {
            let processed = try receiver.processApplicationMessage(data: ct, in: restoredGroup)
            XCTAssertEqual(processed.payload.text, "msg-\(idx + 1)")
        }
        try receiver.saveState(of: restoredGroup)
    }

    func testOutboundEncryptInvalidatesCheckpointAndBlocksRollback() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mls-receive-fence-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sender = try makeClient(userId: "sender-fence", root: root)
        let receiver = try makeClient(userId: "receiver-fence", root: root)
        defer { try? sender.reset(); try? receiver.reset() }

        let cid = "messaging:proj:cp-fence-\(UUID().uuidString.lowercased())"
        let (senderGroup, receiverGroup) = try establishPairGroup(cid: cid, sender: sender, receiver: receiver)

        let incoming = try sender.encrypt(inputData: Data("{\"text\":\"before-send\"}".utf8), in: senderGroup)
        let fenceBefore = receiver.currentReceiveOutboundFence(cid: cid, groupId: receiverGroup.groupId())

        XCTAssertTrue(receiver.captureReceiveCheckpoint(cid: cid, group: receiverGroup))
        _ = try receiver.processApplicationMessage(data: incoming, in: receiverGroup)
        try receiver.saveState(of: receiverGroup)

        // Perform an outbound encrypt on the same group: MUST bump outbound_fence and delete checkpoint.
        _ = try receiver.encrypt(inputData: Data("{\"text\":\"outbound-reply\"}".utf8), in: receiverGroup)

        let fenceAfter = receiver.currentReceiveOutboundFence(cid: cid, groupId: receiverGroup.groupId())
        XCTAssertGreaterThan(fenceAfter, fenceBefore)
        XCTAssertFalse(receiver.rollbackReceiveCheckpointIfSafe(cid: cid, group: receiverGroup))
        XCTAssertFalse(receiver.recoverPendingReceiveCheckpoint(cid: cid))
    }

    func testCrashRecoveryRestoresTargetGroupWithoutAffectingOtherGroups() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mls-receive-iso-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sender = try makeClient(userId: "sender-iso", root: root)
        let receiver = try makeClient(userId: "receiver-iso", root: root)
        defer { try? sender.reset(); try? receiver.reset() }

        let cidA = "messaging:proj:cp-iso-a-\(UUID().uuidString.lowercased())"
        let cidB = "messaging:proj:cp-iso-b-\(UUID().uuidString.lowercased())"
        let (senderA, receiverA) = try establishPairGroup(cid: cidA, sender: sender, receiver: receiver)
        let (senderB, receiverB) = try establishPairGroup(cid: cidB, sender: sender, receiver: receiver)

        let ctA = try sender.encrypt(inputData: Data("{\"text\":\"group-a-msg\"}".utf8), in: senderA)
        let ctB1 = try sender.encrypt(inputData: Data("{\"text\":\"group-b-msg-1\"}".utf8), in: senderB)
        let ctB2 = try sender.encrypt(inputData: Data("{\"text\":\"group-b-msg-2\"}".utf8), in: senderB)

        // Group A: capture checkpoint, decrypt + saveState, then crash before commitReceiveCheckpoint.
        XCTAssertTrue(receiver.captureReceiveCheckpoint(cid: cidA, group: receiverA))
        _ = try receiver.processApplicationMessage(data: ctA, in: receiverA)
        try receiver.saveState(of: receiverA)

        // Group B: normal committed decrypt of msg-1.
        XCTAssertTrue(receiver.captureReceiveCheckpoint(cid: cidB, group: receiverB))
        let resB1 = try receiver.processApplicationMessage(data: ctB1, in: receiverB)
        XCTAssertEqual(resB1.payload.text, "group-b-msg-1")
        try receiver.saveState(of: receiverB)
        receiver.commitReceiveCheckpoint(cid: cidB)

        // Crash recovery on startup: recovers Group A, leaves Group B untouched.
        XCTAssertTrue(receiver.recoverPendingReceiveCheckpoint(cid: cidA))
        XCTAssertFalse(receiver.recoverPendingReceiveCheckpoint(cid: cidB))

        // Group A can re-decrypt ctA cleanly!
        let restoredA = try receiver.loadGroup(with: cidA)
        let resA = try receiver.processApplicationMessage(data: ctA, in: restoredA)
        XCTAssertEqual(resA.payload.text, "group-a-msg")

        // Group B stays advanced past ctB1 and decrypts ctB2 cleanly!
        let loadedB = try receiver.loadGroup(with: cidB)
        XCTAssertThrowsError(try receiver.processApplicationMessage(data: ctB1, in: loadedB))
        let resB2 = try receiver.processApplicationMessage(data: ctB2, in: loadedB)
        XCTAssertEqual(resB2.payload.text, "group-b-msg-2")
    }
}
