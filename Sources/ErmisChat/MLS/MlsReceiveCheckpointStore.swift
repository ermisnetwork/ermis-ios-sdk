import Foundation
import SQLite3

/// Receive-only pre-batch OpenMLS group state checkpoint store.
///
/// Captures the exact per-`group_id` SQLite rows of the 4 OpenMLS group tables
/// (`openmls_group_data`, `openmls_epoch_keys_pairs`, `openmls_proposals`, `openmls_own_leaf_nodes`)
/// right before a receive-only `saveState(of:)` so that if a receive/offline-sync batch fails or
/// crashes after `saveState(of:)` writes to OpenMLS SQLite (before durable inbox/Core Data commit),
/// the group state can be atomically rolled back without burning one-time MLS ratchet keys.
///
/// **MLS Nonce-Reuse Safety Invariant**:
/// Every outbound operation (`createMessage`, `createMessageWithAad`, `addMembers`, `removeMembers`,
/// `selfUpdate`, `commitMemberAddWithRemovals`, `mergePendingCommit`, `externalJoin`, `deleteGroup`)
/// MUST call `invalidateForOutbound(cid:)` BEFORE executing. That atomically increments the
/// persistent per-scope `outbound_fence` and deletes any stored checkpoint, making rollback across
/// an outbound send or commit mathematically impossible (0% AEAD nonce reuse risk).
final class MlsReceiveCheckpointStore {
    struct CheckpointMetadata: Equatable {
        let cid: String
        let groupId: Data
        let providerPath: String
        let epoch: UInt64
        let outboundFence: Int64
    }

    private struct GroupDataRow: Codable {
        let providerVersion: Int64
        let dataType: String
        let groupData: Data
    }

    private struct EpochKeyPairRow: Codable {
        let providerVersion: Int64
        let epochId: Data
        let leafIndex: Int64
        let keyPairs: Data
    }

    private struct ProposalRow: Codable {
        let providerVersion: Int64
        let proposalRef: Data
        let proposal: Data
    }

    private struct OwnLeafNodeRow: Codable {
        let providerVersion: Int64
        let leafNode: Data
    }

    private struct GroupSnapshot: Codable {
        let groupData: [GroupDataRow]
        let epochKeyPairs: [EpochKeyPairRow]
        let proposals: [ProposalRow]
        let ownLeafNodes: [OwnLeafNodeRow]
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let databaseURL: URL
    private let lock = NSLock()
    private var db: OpaquePointer?

    init(databaseURL: URL) throws {
        self.databaseURL = databaseURL
        let parent = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(
            databaseURL.path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw ClientError.Unexpected("Failed to open MlsReceiveCheckpointStore sqlite (rc=\(rc)).")
        }
        sqlite3_busy_timeout(handle, 5_000)
        self.db = handle
        try createSchemaLocked()
    }

    deinit {
        close()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
    }

    func currentOutboundFence(cid: String, groupId: Data? = nil) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return currentOutboundFenceLocked(key: cid)
            + (groupId.map { currentOutboundFenceLocked(key: Self.groupFenceKey($0)) } ?? 0)
    }

    /// MUST be called BEFORE any outbound MLS operation (`createMessage`, `addMembers`,
    /// `removeMembers`, `selfUpdate`, `commit*`, `mergePendingCommit`, `externalJoin`, `deleteGroup`).
    @discardableResult
    func invalidateForOutbound(cid: String, groupId: Data? = nil) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return 0 }
        guard execLocked(db, "BEGIN IMMEDIATE") else { return 0 }
        let next = bumpFenceLocked(db, key: cid)
        var groupKeys = Set<String>()
        if let groupId { groupKeys.insert(Self.groupFenceKey(groupId)) }
        var selectStmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT group_id FROM receive_checkpoint WHERE scope_cid = ?",
            -1,
            &selectStmt,
            nil
        ) == SQLITE_OK, let selectStmt {
            sqlite3_bind_text(selectStmt, 1, cid, -1, Self.sqliteTransient)
            while sqlite3_step(selectStmt) == SQLITE_ROW {
                groupKeys.insert(Self.groupFenceKey(readBlob(selectStmt, column: 0)))
            }
            sqlite3_finalize(selectStmt)
        }
        var ok = next > 0
        for gKey in groupKeys {
            ok = ok && (bumpFenceLocked(db, key: gKey) > 0)
        }
        if ok {
            deleteCheckpointLocked(db, cid: cid)
            if let groupId { deleteCheckpointByGroupIdLocked(db, groupId: groupId) }
            _ = execLocked(db, "COMMIT")
        } else {
            _ = execLocked(db, "ROLLBACK")
        }
        return next
    }

    /// Invalidates checkpoints and bumps outbound fence by `groupId` when `cid` is not available.
    @discardableResult
    func invalidateForOutbound(groupId: Data) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return 0 }
        guard execLocked(db, "BEGIN IMMEDIATE") else { return 0 }
        let next = bumpFenceLocked(db, key: Self.groupFenceKey(groupId))
        var cids: [String] = []
        var selectStmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT scope_cid FROM receive_checkpoint WHERE group_id = ?",
            -1,
            &selectStmt,
            nil
        ) == SQLITE_OK, let selectStmt {
            bindBlob(selectStmt, index: 1, data: groupId)
            while sqlite3_step(selectStmt) == SQLITE_ROW {
                cids.append(String(cString: sqlite3_column_text(selectStmt, 0)))
            }
            sqlite3_finalize(selectStmt)
        }
        var ok = next > 0
        for cid in cids {
            ok = ok && (bumpFenceLocked(db, key: cid) > 0)
        }
        if ok {
            deleteCheckpointByGroupIdLocked(db, groupId: groupId)
            _ = execLocked(db, "COMMIT")
        } else {
            _ = execLocked(db, "ROLLBACK")
        }
        return next
    }

    /// Captures a receive-only pre-save snapshot for `groupId` in `providerPath`.
    @discardableResult
    func capture(cid: String, groupId: Data, providerPath: String, epoch: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let db, FileManager.default.fileExists(atPath: providerPath) else { return false }
        guard let snapshot = readGroupSnapshot(providerPath: providerPath, groupId: groupId),
              !snapshot.groupData.isEmpty,
              let payload = try? JSONEncoder().encode(snapshot) else {
            return false
        }
        guard execLocked(db, "BEGIN IMMEDIATE") else { return false }
        let fence = currentOutboundFenceLocked(key: cid)
            + currentOutboundFenceLocked(key: Self.groupFenceKey(groupId))
        var stmt: OpaquePointer?
        var ok = false
        if sqlite3_prepare_v2(
            db,
            """
            INSERT OR REPLACE INTO receive_checkpoint
            (scope_cid, group_id, provider_path, epoch, outbound_fence, snapshot, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt {
            sqlite3_bind_text(stmt, 1, cid, -1, Self.sqliteTransient)
            bindBlob(stmt, index: 2, data: groupId)
            sqlite3_bind_text(stmt, 3, providerPath, -1, Self.sqliteTransient)
            sqlite3_bind_int64(stmt, 4, Int64(bitPattern: epoch))
            sqlite3_bind_int64(stmt, 5, fence)
            bindBlob(stmt, index: 6, data: payload)
            sqlite3_bind_int64(stmt, 7, Int64(Date().timeIntervalSince1970 * 1000))
            ok = sqlite3_step(stmt) == SQLITE_DONE
            sqlite3_finalize(stmt)
        }
        if ok {
            _ = execLocked(db, "COMMIT")
        } else {
            _ = execLocked(db, "ROLLBACK")
        }
        return ok
    }

    func commit(cid: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        deleteCheckpointLocked(db, cid: cid)
    }

    func pendingCheckpoint(cid: String) -> CheckpointMetadata? {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT group_id, provider_path, epoch, outbound_fence FROM receive_checkpoint WHERE scope_cid = ?",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, cid, -1, Self.sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let groupId = readBlob(stmt, column: 0)
        let providerPath = String(cString: sqlite3_column_text(stmt, 1))
        let epoch = UInt64(bitPattern: sqlite3_column_int64(stmt, 2))
        let fence = sqlite3_column_int64(stmt, 3)
        return CheckpointMetadata(cid: cid, groupId: groupId, providerPath: providerPath, epoch: epoch, outboundFence: fence)
    }

    /// Atomically restores the captured pre-batch OpenMLS SQLite rows for `cid` ONLY IF:
    /// 1. A checkpoint exists with matching `expectedGroupId` and `expectedProviderPath`, AND
    /// 2. Its `outbound_fence` still equals `currentOutboundFence(cid)` (proving zero outbound
    ///    sends/commits occurred since capture).
    @discardableResult
    func rollbackIfSafe(
        cid: String,
        expectedGroupId: Data? = nil,
        expectedProviderPath: String? = nil
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return false }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT group_id, provider_path, outbound_fence, snapshot FROM receive_checkpoint WHERE scope_cid = ?",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt else { return false }
        sqlite3_bind_text(stmt, 1, cid, -1, Self.sqliteTransient)
        let hasRow = sqlite3_step(stmt) == SQLITE_ROW
        guard hasRow else {
            sqlite3_finalize(stmt)
            return false
        }
        let groupId = readBlob(stmt, column: 0)
        let providerPath = String(cString: sqlite3_column_text(stmt, 1))
        let checkpointFence = sqlite3_column_int64(stmt, 2)
        let payload = readBlob(stmt, column: 3)
        sqlite3_finalize(stmt)

        let currentFence = currentOutboundFenceLocked(key: cid)
            + currentOutboundFenceLocked(key: Self.groupFenceKey(groupId))
        if checkpointFence != currentFence {
            deleteCheckpointLocked(db, cid: cid)
            return false
        }
        if let expectedGroupId, expectedGroupId != groupId {
            return false
        }
        if let expectedProviderPath, expectedProviderPath != providerPath {
            return false
        }
        guard FileManager.default.fileExists(atPath: providerPath),
              let snapshot = try? JSONDecoder().decode(GroupSnapshot.self, from: payload),
              !snapshot.groupData.isEmpty else {
            deleteCheckpointLocked(db, cid: cid)
            return false
        }

        let restored = writeGroupSnapshot(providerPath: providerPath, groupId: groupId, snapshot: snapshot)
        if restored {
            deleteCheckpointLocked(db, cid: cid)
        }
        return restored
    }

    /// Exports the exact 4-table OpenMLS SQLite snapshot as JSON data for rolling LKG backup.
    func exportGroupSnapshotData(providerPath: String, groupId: Data) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: providerPath),
              let snapshot = readGroupSnapshot(providerPath: providerPath, groupId: groupId),
              !snapshot.groupData.isEmpty else {
            return nil
        }
        return try? JSONEncoder().encode(snapshot)
    }

    /// Atomically restores a verified JSON snapshot into the 4 OpenMLS SQLite tables.
    @discardableResult
    func restoreGroupSnapshotData(providerPath: String, groupId: Data, payload: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: providerPath),
              !payload.isEmpty,
              let snapshot = try? JSONDecoder().decode(GroupSnapshot.self, from: payload),
              !snapshot.groupData.isEmpty else {
            return false
        }
        return writeGroupSnapshot(providerPath: providerPath, groupId: groupId, snapshot: snapshot)
    }

    // MARK: - Private SQLite Helpers

    private func createSchemaLocked() throws {
        guard let db else { return }
        let sql = """
        CREATE TABLE IF NOT EXISTS outbound_fence (
            scope_cid TEXT PRIMARY KEY NOT NULL,
            fence INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS receive_checkpoint (
            scope_cid TEXT PRIMARY KEY NOT NULL,
            group_id BLOB NOT NULL,
            provider_path TEXT NOT NULL,
            epoch INTEGER NOT NULL,
            outbound_fence INTEGER NOT NULL,
            snapshot BLOB NOT NULL,
            created_at INTEGER NOT NULL
        );
        """
        guard execLocked(db, sql) else {
            throw ClientError.Unexpected("Failed to initialize MlsReceiveCheckpointStore schema.")
        }
    }

    private func currentOutboundFenceLocked(key: String) -> Int64 {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT fence FROM outbound_fence WHERE scope_cid = ?",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, Self.sqliteTransient)
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : 0
    }

    private func bumpFenceLocked(_ db: OpaquePointer, key: String) -> Int64 {
        let next = currentOutboundFenceLocked(key: key) + 1
        var upsert: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "INSERT OR REPLACE INTO outbound_fence (scope_cid, fence) VALUES (?, ?)",
            -1,
            &upsert,
            nil
        ) == SQLITE_OK, let upsert else { return 0 }
        defer { sqlite3_finalize(upsert) }
        sqlite3_bind_text(upsert, 1, key, -1, Self.sqliteTransient)
        sqlite3_bind_int64(upsert, 2, next)
        return sqlite3_step(upsert) == SQLITE_DONE ? next : 0
    }

    private func deleteCheckpointLocked(_ db: OpaquePointer, cid: String) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM receive_checkpoint WHERE scope_cid = ?", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, cid, -1, Self.sqliteTransient)
        _ = sqlite3_step(stmt)
    }

    private func deleteCheckpointByGroupIdLocked(_ db: OpaquePointer, groupId: Data) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM receive_checkpoint WHERE group_id = ?", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindBlob(stmt, index: 1, data: groupId)
        _ = sqlite3_step(stmt)
    }

    private static func groupFenceKey(_ groupId: Data) -> String {
        "gid:" + groupId.map { String(format: "%02X", $0) }.joined()
    }

    private func readGroupSnapshot(providerPath: String, groupId: Data) -> GroupSnapshot? {
        let storageGroupId = Self.encodeOpenMlsGroupIdBlob(groupId)
        var handle: OpaquePointer?
        // SQLite WAL databases require read-write access to map/create the `-shm` index when
        // opening a fresh connection (pure `SQLITE_OPEN_READONLY` can fail with SQLITE_CANTOPEN
        // if `-shm` is absent). Open read-write with `PRAGMA query_only = ON` and fall back to
        // `SQLITE_OPEN_READONLY` only for read-only filesystems.
        var opened = sqlite3_open_v2(providerPath, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK
        if opened, let openmlsDb = handle {
            _ = execLocked(openmlsDb, "PRAGMA query_only = ON;")
        } else {
            if let handle { sqlite3_close(handle) }
            handle = nil
            opened = sqlite3_open_v2(providerPath, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK
        }
        guard opened, let openmlsDb = handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        defer { sqlite3_close(openmlsDb) }
        sqlite3_busy_timeout(openmlsDb, 5_000)

        // Wrap all 4 table reads in one MVCC WAL read transaction so the snapshot is atomic.
        let beganTx = execLocked(openmlsDb, "BEGIN DEFERRED")
        defer {
            if beganTx {
                _ = execLocked(openmlsDb, "COMMIT")
            }
        }

        var groupData: [GroupDataRow] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(
            openmlsDb,
            "SELECT provider_version, data_type, group_data FROM openmls_group_data WHERE group_id = ?",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt {
            bindBlob(stmt, index: 1, data: storageGroupId)
            while sqlite3_step(stmt) == SQLITE_ROW {
                groupData.append(GroupDataRow(
                    providerVersion: sqlite3_column_int64(stmt, 0),
                    dataType: String(cString: sqlite3_column_text(stmt, 1)),
                    groupData: readBlob(stmt, column: 2)
                ))
            }
            sqlite3_finalize(stmt)
        }

        var epochKeyPairs: [EpochKeyPairRow] = []
        stmt = nil
        if sqlite3_prepare_v2(
            openmlsDb,
            "SELECT provider_version, epoch_id, leaf_index, key_pairs FROM openmls_epoch_keys_pairs WHERE group_id = ?",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt {
            bindBlob(stmt, index: 1, data: storageGroupId)
            while sqlite3_step(stmt) == SQLITE_ROW {
                epochKeyPairs.append(EpochKeyPairRow(
                    providerVersion: sqlite3_column_int64(stmt, 0),
                    epochId: readBlob(stmt, column: 1),
                    leafIndex: sqlite3_column_int64(stmt, 2),
                    keyPairs: readBlob(stmt, column: 3)
                ))
            }
            sqlite3_finalize(stmt)
        }

        var proposals: [ProposalRow] = []
        stmt = nil
        if sqlite3_prepare_v2(
            openmlsDb,
            "SELECT provider_version, proposal_ref, proposal FROM openmls_proposals WHERE group_id = ?",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt {
            bindBlob(stmt, index: 1, data: storageGroupId)
            while sqlite3_step(stmt) == SQLITE_ROW {
                proposals.append(ProposalRow(
                    providerVersion: sqlite3_column_int64(stmt, 0),
                    proposalRef: readBlob(stmt, column: 1),
                    proposal: readBlob(stmt, column: 2)
                ))
            }
            sqlite3_finalize(stmt)
        }

        var ownLeafNodes: [OwnLeafNodeRow] = []
        stmt = nil
        if sqlite3_prepare_v2(
            openmlsDb,
            "SELECT provider_version, leaf_node FROM openmls_own_leaf_nodes WHERE group_id = ?",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt {
            bindBlob(stmt, index: 1, data: storageGroupId)
            while sqlite3_step(stmt) == SQLITE_ROW {
                ownLeafNodes.append(OwnLeafNodeRow(
                    providerVersion: sqlite3_column_int64(stmt, 0),
                    leafNode: readBlob(stmt, column: 1)
                ))
            }
            sqlite3_finalize(stmt)
        }

        return GroupSnapshot(
            groupData: groupData,
            epochKeyPairs: epochKeyPairs,
            proposals: proposals,
            ownLeafNodes: ownLeafNodes
        )
    }

    private func writeGroupSnapshot(providerPath: String, groupId: Data, snapshot: GroupSnapshot) -> Bool {
        let storageGroupId = Self.encodeOpenMlsGroupIdBlob(groupId)
        var handle: OpaquePointer?
        guard sqlite3_open_v2(providerPath, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let openmlsDb = handle else {
            if let handle { sqlite3_close(handle) }
            return false
        }
        defer { sqlite3_close(openmlsDb) }
        sqlite3_busy_timeout(openmlsDb, 5_000)

        guard execLocked(openmlsDb, "BEGIN IMMEDIATE") else { return false }
        let deleteTables = [
            "DELETE FROM openmls_group_data WHERE group_id = ?",
            "DELETE FROM openmls_epoch_keys_pairs WHERE group_id = ?",
            "DELETE FROM openmls_proposals WHERE group_id = ?",
            "DELETE FROM openmls_own_leaf_nodes WHERE group_id = ?"
        ]
        for sql in deleteTables {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(openmlsDb, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                _ = execLocked(openmlsDb, "ROLLBACK")
                return false
            }
            bindBlob(stmt, index: 1, data: storageGroupId)
            let ok = sqlite3_step(stmt) == SQLITE_DONE
            sqlite3_finalize(stmt)
            if !ok {
                _ = execLocked(openmlsDb, "ROLLBACK")
                return false
            }
        }

        for row in snapshot.groupData {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                openmlsDb,
                "INSERT INTO openmls_group_data (provider_version, group_id, data_type, group_data) VALUES (?, ?, ?, ?)",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK, let stmt else {
                _ = execLocked(openmlsDb, "ROLLBACK")
                return false
            }
            sqlite3_bind_int64(stmt, 1, row.providerVersion)
            bindBlob(stmt, index: 2, data: storageGroupId)
            sqlite3_bind_text(stmt, 3, row.dataType, -1, Self.sqliteTransient)
            bindBlob(stmt, index: 4, data: row.groupData)
            let ok = sqlite3_step(stmt) == SQLITE_DONE
            sqlite3_finalize(stmt)
            if !ok {
                _ = execLocked(openmlsDb, "ROLLBACK")
                return false
            }
        }

        for row in snapshot.epochKeyPairs {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                openmlsDb,
                "INSERT INTO openmls_epoch_keys_pairs (provider_version, group_id, epoch_id, leaf_index, key_pairs) VALUES (?, ?, ?, ?, ?)",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK, let stmt else {
                _ = execLocked(openmlsDb, "ROLLBACK")
                return false
            }
            sqlite3_bind_int64(stmt, 1, row.providerVersion)
            bindBlob(stmt, index: 2, data: storageGroupId)
            bindBlob(stmt, index: 3, data: row.epochId)
            sqlite3_bind_int64(stmt, 4, row.leafIndex)
            bindBlob(stmt, index: 5, data: row.keyPairs)
            let ok = sqlite3_step(stmt) == SQLITE_DONE
            sqlite3_finalize(stmt)
            if !ok {
                _ = execLocked(openmlsDb, "ROLLBACK")
                return false
            }
        }

        for row in snapshot.proposals {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                openmlsDb,
                "INSERT INTO openmls_proposals (provider_version, group_id, proposal_ref, proposal) VALUES (?, ?, ?, ?)",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK, let stmt else {
                _ = execLocked(openmlsDb, "ROLLBACK")
                return false
            }
            sqlite3_bind_int64(stmt, 1, row.providerVersion)
            bindBlob(stmt, index: 2, data: storageGroupId)
            bindBlob(stmt, index: 3, data: row.proposalRef)
            bindBlob(stmt, index: 4, data: row.proposal)
            let ok = sqlite3_step(stmt) == SQLITE_DONE
            sqlite3_finalize(stmt)
            if !ok {
                _ = execLocked(openmlsDb, "ROLLBACK")
                return false
            }
        }

        for row in snapshot.ownLeafNodes {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                openmlsDb,
                "INSERT INTO openmls_own_leaf_nodes (provider_version, group_id, leaf_node) VALUES (?, ?, ?)",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK, let stmt else {
                _ = execLocked(openmlsDb, "ROLLBACK")
                return false
            }
            sqlite3_bind_int64(stmt, 1, row.providerVersion)
            bindBlob(stmt, index: 2, data: storageGroupId)
            bindBlob(stmt, index: 3, data: row.leafNode)
            let ok = sqlite3_step(stmt) == SQLITE_DONE
            sqlite3_finalize(stmt)
            if !ok {
                _ = execLocked(openmlsDb, "ROLLBACK")
                return false
            }
        }

        return execLocked(openmlsDb, "COMMIT")
    }

    /// Matches `openmls-bindings` `JsonCodec` serialization of `openmls::group::GroupId { value: VLBytes { vec } }`.
    private static func encodeOpenMlsGroupIdBlob(_ rawGroupId: Data) -> Data {
        let bytes = rawGroupId.map { String($0) }.joined(separator: ",")
        return Data("{\"value\":{\"vec\":[\(bytes)]}}".utf8)
    }

    private func execLocked(_ handle: OpaquePointer, _ sql: String) -> Bool {
        sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK
    }

    private func bindBlob(_ stmt: OpaquePointer, index: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(data.count), Self.sqliteTransient)
        }
    }

    private func readBlob(_ stmt: OpaquePointer, column: Int32) -> Data {
        let len = Int(sqlite3_column_bytes(stmt, column))
        guard len > 0, let ptr = sqlite3_column_blob(stmt, column) else { return Data() }
        return Data(bytes: ptr, count: len)
    }
}
