import CoreData
import CryptoKit
import Darwin
import open_mls_ios
import XCTest
@testable import ErmisChat

final class NseE2eeLiteReaderTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nse-e2ee-lite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testOptInPreviewPreferenceDefaultsFalseAndPersists() {
        let suite = "network.ermis.test.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        XCTAssertFalse(NseE2eePreviewSettings.isEnabled(appGroupIdentifier: suite))
        NseE2eePreviewSettings.setEnabled(true, appGroupIdentifier: suite)
        XCTAssertTrue(NseE2eePreviewSettings.isEnabled(appGroupIdentifier: suite))
        NseE2eePreviewSettings.setEnabled(false, appGroupIdentifier: suite)
        XCTAssertFalse(NseE2eePreviewSettings.isEnabled(appGroupIdentifier: suite))
    }

    func testCrossProcessFlockContentionTimesOutAndSucceedsAfterRelease() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lockURL = dir.appendingPathComponent(".nse-e2ee-lite.lock")

        let holder = NseE2eeProcessLock()
        XCTAssertTrue(holder.tryAcquire(lockURL: lockURL, timeout: 0.5))

        let contender = NseE2eeProcessLock()
        XCTAssertFalse(
            contender.tryAcquire(lockURL: lockURL, timeout: 0.15),
            "Second locker must fail closed when lock is already held"
        )

        holder.release()
        XCTAssertTrue(
            contender.tryAcquire(lockURL: lockURL, timeout: 0.5),
            "Contender must acquire lock cleanly once released"
        )
        contender.release()
    }

    func testAtomicPlaintextHandoffJournalRoundTripsAndHydratesCoreData() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let journal = NseE2eePlaintextHandoffJournal(storageRootURL: dir, userId: "alice")
        let payload = E2ePayload(text: "Secret hello from NSE", attachments: [], stickerUrl: nil)
        let cipherHash = SHA256.hash(data: Data([1, 2, 3, 4])).map { String(format: "%02x", $0) }.joined()
        let entry = NseE2eePlaintextHandoffEntry(
            messageId: "msg-nse-1",
            cid: "messaging:proj:dm1",
            scopeCid: "messaging:proj:dm1",
            ciphertextSha256Hex: cipherHash,
            payload: payload
        )

        try journal.writeAtomic(entry)
        let readBack = try XCTUnwrap(journal.read(messageId: "msg-nse-1"))
        XCTAssertEqual(readBack.payload.text, "Secret hello from NSE")
        XCTAssertEqual(readBack.ciphertextSha256Hex, cipherHash)

        let consumed = journal.consumeAll()
        XCTAssertEqual(consumed.count, 1)
        XCTAssertEqual(consumed.first?.messageId, "msg-nse-1")
        XCTAssertNil(journal.read(messageId: "msg-nse-1"), "consumeAll must remove consumed entries")

        // Verify Main App Core Data hydration via saveMessageDecrypt
        let database = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !database.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)
        defer {
            for context in database.allContext { context.performAndWait { context.reset() } }
            for store in database.persistentStoreCoordinator.persistentStores {
                try? database.persistentStoreCoordinator.remove(store)
            }
        }

        try database.writeAndWait { session in
            let saved = try session.saveMessageDecrypt(
                payload: readBack.payload,
                messageId: readBack.messageId,
                ciphertextHash: readBack.ciphertextSha256Data
            )
            let hydrated = try saved.asPayload()
            XCTAssertEqual(hydrated.text, "Secret hello from NSE")
        }
    }

    func testLiteReaderDecryptsWithoutMutatingOnDiskRatchetAndFailsClosedOnContentionOrEpochMismatch() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let aliceDb = dir.appendingPathComponent("alice.db")
        let bobDb = dir.appendingPathComponent("bob.db")
        let bobLock = dir.appendingPathComponent(".bob.lock")
        let scopeCid = "messaging:proj-pa4:dm-nse"

        // Create real 2-party MLS group (Alice -> Bob) and encrypt a message
        let ciphertext: Data
        let sentEpoch: UInt64
        do {
            let aliceProvider = try Provider.newWithPath(dbPath: aliceDb.path)
            let aliceId = try Identity(provider: aliceProvider, userId: "alice")
            try aliceProvider.storeIdentity(userId: "alice", identityBytes: try aliceId.toBytes())

            let bobProvider = try Provider.newWithPath(dbPath: bobDb.path)
            let bobId = try Identity(provider: bobProvider, userId: "bob")
            try bobProvider.storeIdentity(userId: "bob", identityBytes: try bobId.toBytes())
            let bobKp = try bobId.keyPackage(provider: bobProvider)

            let aliceGroup = try Group.createWithCid(provider: aliceProvider, founder: aliceId, cid: scopeCid)
            let added = try aliceGroup.addMembers(provider: aliceProvider, sender: aliceId, newMembers: [bobKp])
            try aliceGroup.mergePendingCommit(provider: aliceProvider)
            try aliceGroup.saveState(provider: aliceProvider)
            let ratchetTree = aliceGroup.exportRatchetTree()

            let bobGroup = try Group.joinWithWelcomeWithPolicy(
                provider: bobProvider,
                welcome: try XCTUnwrap(added.welcome),
                ratchetTree: ratchetTree,
                allowExpiredTreeLeaves: true
            )
            try bobGroup.saveState(provider: bobProvider)

            let payloadBytes = try JSONEncoder().encode(
                E2ePayload(text: "Hello from Alice over E2EE!", attachments: [], stickerUrl: nil)
            )
            ciphertext = try aliceGroup.createMessage(provider: aliceProvider, sender: aliceId, plaintext: payloadBytes)
            sentEpoch = aliceGroup.epoch()
            try aliceGroup.saveState(provider: aliceProvider)
        }

        // 1. Fail closed if Main App currently holds MlsProviderScopeLease
        do {
            let mainAppLease = try MlsProviderScopeLease(databaseURL: bobDb)
            defer { _ = mainAppLease }
            let blocked = NseE2eeLiteReader.decryptSingleCiphertextInMemory(
                databaseURL: bobDb,
                lockURL: bobLock,
                scopeCid: scopeCid,
                expectedEpoch: sentEpoch,
                ciphertext: ciphertext,
                lockTimeout: 0.2
            )
            XCTAssertNil(blocked, "NSE must fail closed when Main App holds MlsProviderScopeLease")
        }

        // 2. Fail closed on epoch mismatch (simulates pending Commit / External Join / PIN needed)
        let wrongEpoch = NseE2eeLiteReader.decryptSingleCiphertextInMemory(
            databaseURL: bobDb,
            lockURL: bobLock,
            scopeCid: scopeCid,
            expectedEpoch: sentEpoch + 1,
            ciphertext: ciphertext,
            lockTimeout: 0.2
        )
        XCTAssertNil(wrongEpoch, "NSE must fail closed on epoch mismatch")

        // 3. Decrypt via NSE Lite Reader (zero SQLite ratchet write!)
        let decrypted = try XCTUnwrap(
            NseE2eeLiteReader.decryptSingleCiphertextInMemory(
                databaseURL: bobDb,
                lockURL: bobLock,
                scopeCid: scopeCid,
                expectedEpoch: sentEpoch,
                ciphertext: ciphertext,
                lockTimeout: 0.5
            )
        )
        XCTAssertEqual(decrypted.text, "Hello from Alice over E2EE!")
        XCTAssertEqual(NseE2eeLiteReader.formatPreviewText(from: decrypted), "Hello from Alice over E2EE!")

        // 4. Prove on-disk OpenMLS ratchet was NOT consumed/corrupted: Main App can STILL decrypt the same ciphertext!
        do {
            let bobProvider = try Provider.newWithPath(dbPath: bobDb.path)
            let bobGroup = try Group.loadFromStorage(provider: bobProvider, cid: scopeCid)
            let processed = try bobGroup.processMessageDeferred(provider: bobProvider, msg: ciphertext)
            let mainPayload = try JSONDecoder().decode(E2ePayload.self, from: try XCTUnwrap(processed.content))
            XCTAssertEqual(mainPayload.text, "Hello from Alice over E2EE!")
        }
    }
}
