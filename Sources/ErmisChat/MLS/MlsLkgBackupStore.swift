import Foundation
import CryptoKit

struct MlsLkgOwnerFence: Codable, Equatable {
    let userId: String
    let deviceId: String
    let signerPubKeySha256: String
    let backendOrigin: String
    let providerScope: String

    func normalized() -> MlsLkgOwnerFence {
        MlsLkgOwnerFence(
            userId: userId,
            deviceId: deviceId,
            signerPubKeySha256: signerPubKeySha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            backendOrigin: backendOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .lowercased(),
            providerScope: providerScope
        )
    }
}

struct MlsLkgCursorSnapshot: Codable, Equatable {
    let createdAt: String?
    let eventId: String?
}

struct MlsLkgBackupRecord: Codable, Equatable {
    let version: Int
    let owner: MlsLkgOwnerFence
    let cid: String
    let groupId: Data
    let providerPath: String
    let epoch: UInt64
    let outboundFence: Int64
    let snapshotPayload: Data
    let snapshotSha256: String
    let cursor: MlsLkgCursorSnapshot?
    let trigger: String
    let savedAtMs: Int64
}

enum MlsLkgRollbackDecision: String, Equatable {
    case allowed
    case noBackup
    case invalidRecord
    case ownerFenceMismatch
    case checksumMismatch
    case outboundFenceAdvanced
    case groupMismatch
    case applyFailed
}

struct MlsLkgRestoreResult: Equatable {
    let restored: Bool
    let decision: MlsLkgRollbackDecision
    let cursor: MlsLkgCursorSnapshot?
    let epoch: UInt64?
    let trigger: String?
}

/// Atomic rolling Last-Known-Good (LKG) MLS state backup store for iOS.
///
/// Security & durability invariants:
/// - Bound strictly to owner-fence `(userId, deviceId, signerPubKeySha256, backendOrigin, providerScope)`.
/// - Atomic write-then-verify: writes candidate record to `<scope>.lkg.json.tmp`, reads back &
///   verifies SHA-256 + owner-fence before atomically replacing `<scope>.lkg.json`, so an existing
///   verified LKG backup is NEVER overwritten by a truncated/failed write.
/// - Rollback verifies owner-fence, SHA-256 checksum, group identity, AND monotonic `outboundFence`
///   equality (0% AEAD nonce reuse risk across outbound sends/commits).
final class MlsLkgBackupStore {
    private let directoryURL: URL
    private let expectedOwner: MlsLkgOwnerFence
    private let lock = NSLock()

    init(directoryURL: URL, owner: MlsLkgOwnerFence) {
        self.directoryURL = directoryURL
        self.expectedOwner = owner.normalized()
    }

    @discardableResult
    func saveVerifiedSnapshot(
        cid: String,
        groupId: Data,
        providerPath: String,
        epoch: UInt64,
        outboundFence: Int64,
        snapshotBytes: Data,
        cursor: MlsLkgCursorSnapshot?,
        trigger: String,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cid.isEmpty, !groupId.isEmpty, !providerPath.isEmpty, !snapshotBytes.isEmpty, outboundFence >= 0 else {
            return false
        }
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let checksum = Self.sha256Hex(snapshotBytes)
            let record = MlsLkgBackupRecord(
                version: 1,
                owner: expectedOwner,
                cid: cid,
                groupId: groupId,
                providerPath: providerPath,
                epoch: epoch,
                outboundFence: outboundFence,
                snapshotPayload: snapshotBytes,
                snapshotSha256: checksum,
                cursor: cursor,
                trigger: trigger,
                savedAtMs: nowMs
            )
            let encoded = try JSONEncoder().encode(record)
            let targetURL = activeFileURL(for: cid)
            let stagingURL = directoryURL.appendingPathComponent("\(scopeKey(for: cid)).lkg.json.tmp")
            try encoded.write(to: stagingURL, options: [.atomic])

            // Read back staging & verify SHA-256 + owner-fence before promoting.
            guard let staged = parseAndVerify(at: stagingURL),
                  staged.snapshotSha256 == checksum,
                  staged.owner.normalized() == expectedOwner,
                  staged.cid == cid else {
                try? FileManager.default.removeItem(at: stagingURL)
                return false
            }

            if FileManager.default.fileExists(atPath: targetURL.path) {
                _ = try FileManager.default.replaceItemAt(targetURL, withItemAt: stagingURL)
            } else {
                try FileManager.default.moveItem(at: stagingURL, to: targetURL)
            }

            guard let promoted = parseAndVerify(at: targetURL),
                  promoted.snapshotSha256 == checksum else {
                return false
            }
            return true
        } catch {
            return false
        }
    }

    func load(cid: String) -> MlsLkgBackupRecord? {
        lock.lock()
        defer { lock.unlock() }
        let url = activeFileURL(for: cid)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(MlsLkgBackupRecord.self, from: data)
    }

    func evaluateRollback(
        cid: String,
        owner: MlsLkgOwnerFence,
        currentOutboundFence: Int64,
        expectedGroupId: Data? = nil
    ) -> (MlsLkgRollbackDecision, MlsLkgBackupRecord?) {
        lock.lock()
        defer { lock.unlock() }
        let url = activeFileURL(for: cid)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return (.noBackup, nil)
        }
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(MlsLkgBackupRecord.self, from: data),
              record.version == 1,
              record.cid == cid,
              !record.snapshotPayload.isEmpty else {
            return (.invalidRecord, nil)
        }
        guard record.owner.normalized() == owner.normalized() else {
            return (.ownerFenceMismatch, nil)
        }
        guard Self.sha256Hex(record.snapshotPayload) == record.snapshotSha256.lowercased() else {
            return (.checksumMismatch, nil)
        }
        if let expectedGroupId, record.groupId != expectedGroupId {
            return (.groupMismatch, nil)
        }
        guard record.outboundFence == currentOutboundFence else {
            return (.outboundFenceAdvanced, nil)
        }
        return (.allowed, record)
    }

    @discardableResult
    func restoreIfSafe(
        cid: String,
        owner: MlsLkgOwnerFence,
        currentOutboundFence: Int64,
        expectedGroupId: Data? = nil,
        applySnapshot: (_ providerPath: String, _ groupId: Data, _ snapshotBytes: Data) -> Bool
    ) -> MlsLkgRestoreResult {
        let (decision, record) = evaluateRollback(
            cid: cid,
            owner: owner,
            currentOutboundFence: currentOutboundFence,
            expectedGroupId: expectedGroupId
        )
        guard decision == .allowed, let record else {
            return MlsLkgRestoreResult(restored: false, decision: decision, cursor: nil, epoch: nil, trigger: nil)
        }
        guard applySnapshot(record.providerPath, record.groupId, record.snapshotPayload) else {
            return MlsLkgRestoreResult(restored: false, decision: .applyFailed, cursor: nil, epoch: nil, trigger: nil)
        }
        return MlsLkgRestoreResult(
            restored: true,
            decision: .allowed,
            cursor: record.cursor,
            epoch: record.epoch,
            trigger: record.trigger
        )
    }

    func activeFileURL(for cid: String) -> URL {
        directoryURL.appendingPathComponent("\(scopeKey(for: cid)).lkg.json")
    }

    private func scopeKey(for cid: String) -> String {
        let raw = "\(expectedOwner.userId)|\(expectedOwner.deviceId)|\(expectedOwner.backendOrigin)|\(cid)"
        return Self.sha256Hex(Data(raw.utf8))
    }

    private func parseAndVerify(at url: URL) -> MlsLkgBackupRecord? {
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(MlsLkgBackupRecord.self, from: data),
              record.version == 1,
              !record.snapshotPayload.isEmpty,
              Self.sha256Hex(record.snapshotPayload) == record.snapshotSha256.lowercased() else {
            return nil
        }
        return record
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
