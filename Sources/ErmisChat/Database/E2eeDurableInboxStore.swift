//
// Copyright 2026 Ermis Inc.
//

import CoreData
import CryptoKit
import Foundation

/// Serializes durable E2EE inbox and checkpoint writes through the database writer context.
///
/// `fetchCursor` means that the server page is stored locally. It never means that MLS or the
/// message database has applied the page. `applyCursor` advances separately after each event's
/// complete local transaction.
final class E2eeDurableInboxStore {
    static let supersededCommitCategory = "protocol_superseded"
    static let noMatchingKeyPackageJoinCategory = "welcome_no_matching_key_package"

    struct Limits: Equatable {
        let scopeWarningCount: Int
        let scopeMaximumCount: Int
        let accountWarningCount: Int
        let accountMaximumCount: Int
        let pageMaximumRawBytes: Int

        static let `default` = Limits(
            scopeWarningCount: 1_000,
            scopeMaximumCount: 2_000,
            accountWarningCount: 5_000,
            accountMaximumCount: 10_000,
            pageMaximumRawBytes: 16 * 1_024 * 1_024
        )
    }

    struct BacklogSnapshot: Equatable {
        let scopeCid: String
        let scopePendingCount: Int
        let accountPendingCount: Int
        let insertedEventCount: Int
        let pageRawBytes: Int
        let warningThresholdExceeded: Bool
    }

    struct PersistPageResult {
        let insertedEvents: [E2eSyncEventEnvelope]
        let fetchCursor: ScopeSyncCursorPayload?
        let backlog: BacklogSnapshot
    }

    struct BatchPageInput {
        let scopeCid: String
        let events: [E2eSyncEventEnvelope]
        let hasMore: Bool
        let nextCursor: ScopeSyncCursorPayload?
        let allowFilteredNextCursor: Bool
    }

    enum BatchScopeApplyEntry {
        case decrypted(E2eSyncEventEnvelope)
        case terminalFailed(envelope: E2eSyncEventEnvelope, category: String, details: String)

        var envelope: E2eSyncEventEnvelope {
            switch self {
            case .decrypted(let env): return env
            case .terminalFailed(let env, _, _): return env
            }
        }
    }

    struct BatchScopeApplyInput {
        let scopeCid: String
        let entries: [BatchScopeApplyEntry]
    }

    struct CommitPersistenceProof: Equatable {
        let ciphertextHash: Data
        let targetEpoch: UInt64
        let mlsStatePersisted: Bool
    }

    struct LocalJoinReceiptProof: Equatable {
        let commitHash: Data
        let epoch: UInt64
        let requestDeviceId: String
        let status: E2eeLocalJoinReceiptStatus
    }

    /// Supplied only by the serialized native owner after verifying that this exact merged
    /// receipt still belongs to its operational installation, with no candidate in flight.
    struct InstalledJoinReceiptWitness {
        let receipt: LocalJoinReceiptProof
        let generation: UInt64
        let groupId: Data?
    }

    private let database: DatabaseContainer
    private let limits: Limits

    init(database: DatabaseContainer, limits: Limits = .default) {
        self.database = database
        self.limits = limits
    }

    /// Persists a complete server page and its fetch cursor in one Core Data transaction.
    /// A page with `hasMore == true` must provide an authoritative composite cursor.
    func persistPage(
        accountId: String,
        scopeCid: String,
        events: [E2eSyncEventEnvelope],
        hasMore: Bool,
        nextCursor: ScopeSyncCursorPayload?,
        allowFilteredNextCursor: Bool = false
    ) throws -> PersistPageResult {
        guard !hasMore || nextCursor != nil else {
            throw E2eeDurableInboxError.invalidPagination(scopeCid: scopeCid)
        }
        // An index pointer can become visible before its event payload. Advancing through
        // an empty/incomplete page would permanently skip that application ciphertext unless
        // the server explicitly attested that bounded filtered scanning produced an empty
        // `has_more` page whose cursor is safe to persist (`allowFilteredNextCursor == true`).
        let canUseFilteredNextCursor = allowFilteredNextCursor && events.isEmpty && hasMore
        if !canUseFilteredNextCursor, let nextCursor, !events.contains(where: {
            $0.eventId.lowercased() == nextCursor.eventId.lowercased() && $0.createdAtRaw == nextCursor.createdAt
        }) {
            throw E2eeDurableInboxError.invalidPagination(scopeCid: scopeCid)
        }

        var pageRawBytes = 0
        for event in events {
            let addition = pageRawBytes.addingReportingOverflow(event.rawEnvelope.count)
            guard !addition.overflow else {
                throw E2eeDurableInboxError.pageTooLarge(
                    scopeCid: scopeCid,
                    rawBytes: .max,
                    maximumRawBytes: limits.pageMaximumRawBytes
                )
            }
            pageRawBytes = addition.partialValue
        }
        guard pageRawBytes <= limits.pageMaximumRawBytes else {
            throw E2eeDurableInboxError.pageTooLarge(
                scopeCid: scopeCid,
                rawBytes: pageRawBytes,
                maximumRawBytes: limits.pageMaximumRawBytes
            )
        }

        var insertedEvents: [E2eSyncEventEnvelope] = []
        var backlog: BacklogSnapshot?
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let existingById = try E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventIds: Array(Set(events.map(\.eventId))),
                context: context
            )
            var pageInsertions: [String: E2eSyncEventEnvelope] = [:]
            for envelope in events {
                if let first = pageInsertions[envelope.eventId] {
                    guard E2eeScopeEnvelopeIdentity.matches(first.rawEnvelope, envelope.rawEnvelope) else {
                        throw E2eeDurableInboxError.duplicateEventPayloadMismatch(eventId: envelope.eventId)
                    }
                    continue
                }
                if let existing = existingById[envelope.eventId] {
                    let canonicalStoredEnvelope = try E2eeWireJSONCanonicalizer.canonicalizeJSONData(
                        existing.rawEnvelope
                    )
                    guard E2eeScopeEnvelopeIdentity.matches(canonicalStoredEnvelope, envelope.rawEnvelope) else {
                        MlsIncomingTrace.recordDuplicate(uuid: envelope.eventId, stored: canonicalStoredEnvelope, incoming: envelope.rawEnvelope)
                        throw E2eeDurableInboxError.duplicateEventPayloadMismatch(
                            eventId: envelope.eventId
                        )
                    }
                    if existing.rawEnvelope != canonicalStoredEnvelope {
                        existing.rawEnvelope = canonicalStoredEnvelope
                    }
                } else {
                    insertedEvents.append(envelope)
                    pageInsertions[envelope.eventId] = envelope
                }
            }

            let currentScopePending = try E2eeInboxEventDTO.pendingCount(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            )
            let currentAccountPending = try E2eeInboxEventDTO.pendingCount(
                accountId: accountId,
                context: context
            )
            let projectedScopePending = currentScopePending + insertedEvents.count
            let projectedAccountPending = currentAccountPending + insertedEvents.count
            guard projectedScopePending <= limits.scopeMaximumCount,
                  projectedAccountPending <= limits.accountMaximumCount else {
                throw E2eeDurableInboxError.backlogLimitExceeded(
                    scopeCid: scopeCid,
                    scopePending: projectedScopePending,
                    accountPending: projectedAccountPending
                )
            }

            backlog = BacklogSnapshot(
                scopeCid: scopeCid,
                scopePendingCount: projectedScopePending,
                accountPendingCount: projectedAccountPending,
                insertedEventCount: insertedEvents.count,
                pageRawBytes: pageRawBytes,
                warningThresholdExceeded: projectedScopePending >= limits.scopeWarningCount
                    || projectedAccountPending >= limits.accountWarningCount
            )

            for envelope in insertedEvents {
                _ = E2eeInboxEventDTO.insertNew(
                    accountId: accountId,
                    scopeCid: scopeCid,
                    envelope: envelope,
                    context: context
                )
            }

            if let nextCursor {
                let checkpoint = try E2eeSyncCheckpointDTO.loadOrCreate(
                    accountId: accountId,
                    scopeCid: scopeCid,
                    context: context
                )
                checkpoint.setFetchCursor(nextCursor)
            }
        }

        guard let backlog else {
            throw ClientError.Unexpected("Durable E2EE backlog accounting did not execute.")
        }
        return PersistPageResult(
            insertedEvents: insertedEvents,
            fetchCursor: nextCursor,
            backlog: backlog
        )
    }

    /// Persists multiple server pages from a single `scope_sync` HTTP chunk in ONE Core Data
    /// `writeAndWait` transaction, isolating per-scope validation/backlog errors so healthy
    /// sibling scopes commit together without per-scope Core Data save amplification.
    func persistPagesBatch(
        accountId: String,
        pages: [BatchPageInput]
    ) -> [String: Result<PersistPageResult, Error>] {
        guard !pages.isEmpty else { return [:] }
        if pages.count == 1, let single = pages.first {
            let result = Result<PersistPageResult, Error> {
                try persistPage(
                    accountId: accountId,
                    scopeCid: single.scopeCid,
                    events: single.events,
                    hasMore: single.hasMore,
                    nextCursor: single.nextCursor,
                    allowFilteredNextCursor: single.allowFilteredNextCursor
                )
            }
            return [single.scopeCid: result]
        }

        var results: [String: Result<PersistPageResult, Error>] = Dictionary(minimumCapacity: pages.count)
        var validInputs: [(BatchPageInput, Int)] = []
        validInputs.reserveCapacity(pages.count)

        for page in pages {
            if page.hasMore && page.nextCursor == nil {
                results[page.scopeCid] = .failure(E2eeDurableInboxError.invalidPagination(scopeCid: page.scopeCid))
                continue
            }
            let canUseFilteredNextCursor = page.allowFilteredNextCursor && page.events.isEmpty && page.hasMore
            if !canUseFilteredNextCursor, let nextCursor = page.nextCursor, !page.events.contains(where: {
                $0.eventId.lowercased() == nextCursor.eventId.lowercased() && $0.createdAtRaw == nextCursor.createdAt
            }) {
                results[page.scopeCid] = .failure(E2eeDurableInboxError.invalidPagination(scopeCid: page.scopeCid))
                continue
            }
            var pageRawBytes = 0
            var overflowed = false
            for event in page.events {
                let addition = pageRawBytes.addingReportingOverflow(event.rawEnvelope.count)
                if addition.overflow {
                    overflowed = true
                    break
                }
                pageRawBytes = addition.partialValue
            }
            if overflowed {
                results[page.scopeCid] = .failure(E2eeDurableInboxError.pageTooLarge(
                    scopeCid: page.scopeCid,
                    rawBytes: .max,
                    maximumRawBytes: limits.pageMaximumRawBytes
                ))
                continue
            }
            if pageRawBytes > limits.pageMaximumRawBytes {
                results[page.scopeCid] = .failure(E2eeDurableInboxError.pageTooLarge(
                    scopeCid: page.scopeCid,
                    rawBytes: pageRawBytes,
                    maximumRawBytes: limits.pageMaximumRawBytes
                ))
                continue
            }
            validInputs.append((page, pageRawBytes))
        }

        guard !validInputs.isEmpty else { return results }

        var stagedResults: [String: Result<PersistPageResult, Error>] = Dictionary(minimumCapacity: validInputs.count)
        do {
            try database.writeAndWait { context in
                guard let context = context as? NSManagedObjectContext else {
                    throw ClientError.Unexpected("Core Data writer context is unavailable.")
                }
                var runningAccountPending = try E2eeInboxEventDTO.pendingCount(
                    accountId: accountId,
                    context: context
                )
                for (page, pageRawBytes) in validInputs {
                    do {
                        let existingById = try E2eeInboxEventDTO.load(
                            accountId: accountId,
                            scopeCid: page.scopeCid,
                            eventIds: Array(Set(page.events.map(\.eventId))),
                            context: context
                        )
                        var insertedEvents: [E2eSyncEventEnvelope] = []
                        insertedEvents.reserveCapacity(page.events.count)
                        var pageInsertions: [String: E2eSyncEventEnvelope] = Dictionary(minimumCapacity: page.events.count)
                        var canonicalUpdates: [(E2eeInboxEventDTO, Data)] = []

                        for envelope in page.events {
                            if let first = pageInsertions[envelope.eventId] {
                                guard E2eeScopeEnvelopeIdentity.matches(first.rawEnvelope, envelope.rawEnvelope) else {
                                    throw E2eeDurableInboxError.duplicateEventPayloadMismatch(eventId: envelope.eventId)
                                }
                                continue
                            }
                            if let existing = existingById[envelope.eventId] {
                                let canonicalStoredEnvelope = try E2eeWireJSONCanonicalizer.canonicalizeJSONData(
                                    existing.rawEnvelope
                                )
                                guard E2eeScopeEnvelopeIdentity.matches(canonicalStoredEnvelope, envelope.rawEnvelope) else {
                                    MlsIncomingTrace.recordDuplicate(
                                        uuid: envelope.eventId,
                                        stored: canonicalStoredEnvelope,
                                        incoming: envelope.rawEnvelope
                                    )
                                    throw E2eeDurableInboxError.duplicateEventPayloadMismatch(eventId: envelope.eventId)
                                }
                                if existing.rawEnvelope != canonicalStoredEnvelope {
                                    canonicalUpdates.append((existing, canonicalStoredEnvelope))
                                }
                            } else {
                                insertedEvents.append(envelope)
                                pageInsertions[envelope.eventId] = envelope
                            }
                        }

                        let currentScopePending = try E2eeInboxEventDTO.pendingCount(
                            accountId: accountId,
                            scopeCid: page.scopeCid,
                            context: context
                        )
                        let projectedScopePending = currentScopePending + insertedEvents.count
                        let projectedAccountPending = runningAccountPending + insertedEvents.count
                        guard projectedScopePending <= limits.scopeMaximumCount,
                              projectedAccountPending <= limits.accountMaximumCount else {
                            throw E2eeDurableInboxError.backlogLimitExceeded(
                                scopeCid: page.scopeCid,
                                scopePending: projectedScopePending,
                                accountPending: projectedAccountPending
                            )
                        }

                        // All checks for this scope passed — mutate context only now!
                        for (existing, canonicalData) in canonicalUpdates {
                            existing.rawEnvelope = canonicalData
                        }
                        for envelope in insertedEvents {
                            _ = E2eeInboxEventDTO.insertNew(
                                accountId: accountId,
                                scopeCid: page.scopeCid,
                                envelope: envelope,
                                context: context
                            )
                        }
                        if let nextCursor = page.nextCursor {
                            let checkpoint = try E2eeSyncCheckpointDTO.loadOrCreate(
                                accountId: accountId,
                                scopeCid: page.scopeCid,
                                context: context
                            )
                            checkpoint.setFetchCursor(nextCursor)
                        }
                        runningAccountPending = projectedAccountPending

                        let backlog = BacklogSnapshot(
                            scopeCid: page.scopeCid,
                            scopePendingCount: projectedScopePending,
                            accountPendingCount: projectedAccountPending,
                            insertedEventCount: insertedEvents.count,
                            pageRawBytes: pageRawBytes,
                            warningThresholdExceeded: projectedScopePending >= limits.scopeWarningCount
                                || projectedAccountPending >= limits.accountWarningCount
                        )
                        stagedResults[page.scopeCid] = .success(PersistPageResult(
                            insertedEvents: insertedEvents,
                            fetchCursor: page.nextCursor,
                            backlog: backlog
                        ))
                    } catch {
                        stagedResults[page.scopeCid] = .failure(error)
                    }
                }
            }
            for (scopeCid, res) in stagedResults {
                results[scopeCid] = res
            }
        } catch {
            // Core Data commit itself failed -> mark all validInputs failed cleanly.
            for (page, _) in validInputs {
                if case .failure = stagedResults[page.scopeCid] {
                    results[page.scopeCid] = stagedResults[page.scopeCid]
                } else {
                    results[page.scopeCid] = .failure(error)
                }
            }
        }
        return results
    }

    /// A retained-group recovery processes only cryptographically proven missing commits.
    /// Preserve both ordinary cursors; older protocol must not erase later durable fetch state.
    func markRecoveredCommitApplied(accountId: String, scopeCid: String, eventId: String) throws {
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext,
                  let event = try E2eeInboxEventDTO.load(accountId: accountId, scopeCid: scopeCid,
                                                       eventId: eventId, context: context),
                  event.mlsStatePersisted, event.protocolCiphertextHash != nil,
                  event.protocolTargetEpoch > 0 else {
                throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: eventId)
            }
            event.appliedAt = Date().bridgeDate
            event.failureCategory = nil
        }
    }

    func loadPendingEvents(accountId: String, scopeCid: String) throws -> [E2eSyncEventEnvelope] {
        try readAndWait { context in
            let events = try E2eeInboxEventDTO.loadPending(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            ).map { try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: $0.rawEnvelope) }
            return events.sorted(by: E2eSyncEventEnvelope.canonicalScopeSyncOrder)
        }
    }

    /// Returns only the canonical pending prefix. A page may contain several event kinds with
    /// the same timestamp, so the earliest timestamp bucket is always decoded in full before
    /// the Bellboy kind-rank ordering is applied. This keeps a bounded scheduler from ever
    /// letting an application event overtake a same-timestamp protocol event.
    func loadPendingPrefix(
        accountId: String,
        scopeCid: String,
        limit: Int = 100
    ) throws -> [E2eSyncEventEnvelope] {
        precondition(limit > 0)
        return try readAndWait { context in
            func boundedCanonicalPrefix(
                _ rows: [E2eeInboxEventDTO],
                capacity: Int
            ) throws -> [E2eSyncEventEnvelope] {
                guard capacity > 0 else { return [] }
                var prefix: [E2eSyncEventEnvelope] = []
                prefix.reserveCapacity(capacity)
                for row in rows {
                    let envelope = try JSONDecoder.default.decode(
                        E2eSyncEventEnvelope.self,
                        from: row.rawEnvelope
                    )
                    prefix.append(envelope)
                    prefix.sort(by: E2eSyncEventEnvelope.canonicalScopeSyncOrder)
                    if prefix.count > capacity {
                        prefix.removeLast()
                    }
                }
                return prefix
            }

            let earliestRows = try E2eeInboxEventDTO.loadFirstPendingTimestampBucket(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            )
            let earliestBucket = try boundedCanonicalPrefix(earliestRows, capacity: limit)
            guard earliestRows.count < limit else { return earliestBucket }

            // Once the entire earliest bucket is included, a simple Core Data ordered suffix is
            // safe until its final timestamp. Fetch that timestamp bucket in full as well.
            guard let firstDate = earliestBucket.first?.createdAt.bridgeDate else { return [] }
            let suffixRequest = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            suffixRequest.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND appliedAt == nil AND createdAt > %@",
                accountId,
                scopeCid,
                firstDate
            )
            suffixRequest.sortDescriptors = [
                NSSortDescriptor(keyPath: \E2eeInboxEventDTO.createdAt, ascending: true),
                NSSortDescriptor(keyPath: \E2eeInboxEventDTO.eventId, ascending: true)
            ]
            suffixRequest.fetchLimit = limit - earliestBucket.count
            let suffix = try context.fetch(suffixRequest).map {
                try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: $0.rawEnvelope)
            }
            guard let terminalDate = suffix.last?.createdAt else {
                return earliestBucket
            }
            // `fetchLimit` can stop part-way through a same-timestamp bucket. Re-fetch that
            // complete terminal bucket before applying kind rank, otherwise a lexical UUID order
            // could still put application before protocol.
            let terminalRequest = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            terminalRequest.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND appliedAt == nil AND createdAt == %@",
                accountId,
                scopeCid,
                terminalDate.bridgeDate
            )
            let terminalRows = try context.fetch(terminalRequest)
            let beforeTerminal = suffix.filter { $0.createdAt < terminalDate }
            let remainingCapacity = limit - earliestBucket.count - beforeTerminal.count
            let terminalBucket = try boundedCanonicalPrefix(
                terminalRows,
                capacity: remainingCapacity
            )
            return Array((earliestBucket + beforeTerminal + terminalBucket)
                .sorted(by: E2eSyncEventEnvelope.canonicalScopeSyncOrder)
                .prefix(limit))
        }
    }

    func fetchCursor(accountId: String, scopeCid: String) throws -> ScopeSyncCursorPayload? {
        try readAndWait { context in
            try E2eeSyncCheckpointDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            )?.fetchCursor
        }
    }

    func applyCursor(accountId: String, scopeCid: String) throws -> ScopeSyncCursorPayload? {
        try readAndWait { context in
            try E2eeSyncCheckpointDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            )?.applyCursor
        }
    }

    func removedCursor(accountId: String) throws -> RemovedSyncCursorPayload? {
        try readAndWait { context in
            try E2eeSyncCheckpointDTO.load(
                accountId: accountId,
                scopeCid: E2eeSyncCheckpointDTO.removedScope,
                context: context
            )?.removedCursor
        }
    }

    func commitPersistenceProof(
        accountId: String,
        scopeCid: String,
        eventId: String
    ) throws -> CommitPersistenceProof? {
        try readAndWait { context in
            guard let event = try E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: eventId,
                context: context
            ) else {
                throw E2eeDurableInboxError.eventNotFound(eventId: eventId)
            }
            guard let ciphertextHash = event.protocolCiphertextHash,
                  event.protocolTargetEpoch >= 0 else {
                if event.protocolCiphertextHash != nil || event.protocolTargetEpoch >= 0 {
                    throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: eventId)
                }
                return nil
            }
            return CommitPersistenceProof(
                ciphertextHash: ciphertextHash,
                targetEpoch: UInt64(event.protocolTargetEpoch),
                mlsStatePersisted: event.mlsStatePersisted
            )
        }
    }

    func prepareLocalJoinReceipt(
        accountId: String,
        scopeCid: String,
        epoch: UInt64,
        commitHash: Data,
        requestDeviceId: String
    ) throws {
        guard epoch <= UInt64(Int64.max) else {
            throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: scopeCid)
        }
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let receipt = try E2eeLocalJoinReceiptDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            ) ?? (NSEntityDescription.insertNewObject(
                forEntityName: E2eeLocalJoinReceiptDTO.entityName,
                into: context
            ) as! E2eeLocalJoinReceiptDTO)
            let now = Date().bridgeDate
            receipt.accountId = accountId
            receipt.scopeCid = scopeCid
            receipt.epoch = Int64(epoch)
            receipt.commitHash = commitHash
            receipt.requestDeviceId = requestDeviceId
            receipt.status = E2eeLocalJoinReceiptStatus.prepared.rawValue
            receipt.createdAt = now
            receipt.updatedAt = now
            receipt.serverAcceptedAt = nil
            receipt.mergedAt = nil
        }
    }

    func markLocalJoinServerAccepted(accountId: String, scopeCid: String) throws {
        try updateLocalJoinReceipt(accountId: accountId, scopeCid: scopeCid) { receipt, now in
            guard receipt.status == E2eeLocalJoinReceiptStatus.prepared.rawValue ||
                    receipt.status == E2eeLocalJoinReceiptStatus.serverAccepted.rawValue else {
                throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: scopeCid)
            }
            receipt.status = E2eeLocalJoinReceiptStatus.serverAccepted.rawValue
            receipt.serverAcceptedAt = now
        }
    }

    func markLocalJoinMerged(
        accountId: String,
        scopeCid: String,
        firstDecryptableEpoch: UInt64
    ) throws {
        guard firstDecryptableEpoch <= UInt64(Int64.max) else {
            throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: scopeCid)
        }
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            guard let receipt = try E2eeLocalJoinReceiptDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            ), receipt.status == E2eeLocalJoinReceiptStatus.serverAccepted.rawValue ||
                receipt.status == E2eeLocalJoinReceiptStatus.merged.rawValue else {
                throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: scopeCid)
            }
            guard let channelId = try? ChannelId(cid: scopeCid),
                  let channel = context.channel(cid: channelId) else {
                throw ClientError.Unexpected("Missing channel for local join receipt.")
            }
            let now = Date().bridgeDate
            receipt.status = E2eeLocalJoinReceiptStatus.merged.rawValue
            receipt.updatedAt = now
            receipt.mergedAt = now
            channel.mlsFirstDecryptableEpoch = NSNumber(value: firstDecryptableEpoch)
            channel.mlsFirstDecryptableCursorCreatedAt = nil
            channel.mlsFirstDecryptableCursorEventId = nil
            channel.mlsGroupJoinedAt = now
        }
    }

    // Auxiliary local checkpoints never replace the real scope's fetch/apply
    // cursor. Version and all installation dimensions participate in the key.
    static func welcomeBoundaryScope(accountId: String, scopeCid: String, generation: UInt64,
                                     groupId: Data, deviceId: String) throws -> String {
        let binding = try JSONEncoder().encode([accountId, scopeCid, deviceId, String(generation), groupId.base64EncodedString()])
        return "__lor_welcome_v1__:" + SHA256.hash(data: binding).map { String(format: "%02x", $0) }.joined()
    }

    private static func matchesWelcome(_ envelope: E2eSyncEventEnvelope, accountId: String,
                                       generation: UInt64, groupId: Data, deviceId: String) -> Bool {
        guard case .protocol(let data) = envelope.event else { return false }
        return data.type == .welcome && UInt64(exactly: data.groupGeneration) == generation &&
            data.groupId.map({ Data($0) }) == groupId && data.targetDeviceIds?.contains(deviceId) == true &&
            data.targetUserIds?.contains(accountId) == true
    }

    /// Reads at most100 applied envelopes per invocation until an exact pointer
    /// is found. The scan survives restart. Every hot pointer is revalidated.
    func installedWelcomeBoundary(accountId: String, scopeCid: String, generation: UInt64,
                                  groupId: Data, deviceId: String,
                                  onContinuation: (() -> Void)? = nil) throws -> E2eSyncEventEnvelope? {
        var boundary: E2eSyncEventEnvelope?
        var hasMore = false
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let key = try Self.welcomeBoundaryScope(accountId: accountId, scopeCid: scopeCid,
                generation: generation, groupId: groupId, deviceId: deviceId)
            let checkpoint = try E2eeSyncCheckpointDTO.loadOrCreate(accountId: accountId, scopeCid: key, context: context)
            guard (checkpoint.applyCreatedAt == nil) == (checkpoint.applyEventId == nil),
                  (checkpoint.fetchCreatedAt == nil) == (checkpoint.fetchEventId == nil) else {
                throw E2eeDurableInboxError.welcomeBoundaryProofMismatch
            }
            func row(_ cursor: ScopeSyncCursorPayload) throws -> (E2eeInboxEventDTO, E2eSyncEventEnvelope) {
                guard let event = try E2eeInboxEventDTO.load(accountId: accountId, scopeCid: scopeCid,
                    eventId: cursor.eventId, context: context), event.appliedAt != nil, event.failureCategory == nil else {
                    throw E2eeDurableInboxError.welcomeBoundaryProofMismatch
                }
                let envelope = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: event.rawEnvelope)
                guard envelope.eventId == cursor.eventId, envelope.createdAtRaw == cursor.createdAt,
                      event.createdAt == envelope.createdAt.bridgeDate else {
                    throw E2eeDurableInboxError.welcomeBoundaryProofMismatch
                }
                return (event, envelope)
            }
            if let pointer = checkpoint.applyCursor {
                let (_, envelope) = try row(pointer)
                guard Self.matchesWelcome(envelope, accountId: accountId, generation: generation,
                    groupId: groupId, deviceId: deviceId) else { throw E2eeDurableInboxError.welcomeBoundaryProofMismatch }
                boundary = envelope
                return
            }
            let request = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            var predicates = [NSPredicate(format: "accountId == %@ AND scopeCid == %@ AND appliedAt != nil AND failureCategory == nil", accountId, scopeCid)]
            if let cursor = checkpoint.fetchCursor {
                let (last, _) = try row(cursor)
                predicates.append(NSPredicate(format: "createdAt < %@ OR (createdAt == %@ AND eventId < %@)", last.createdAt, last.createdAt, last.eventId))
            }
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
            request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: false), NSSortDescriptor(key: "eventId", ascending: false)]
            request.fetchLimit = 100
            let rows = try context.fetch(request)
            for row in rows {
                let envelope = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: row.rawEnvelope)
                guard row.eventId == envelope.eventId, row.createdAt == envelope.createdAt.bridgeDate else {
                    throw E2eeDurableInboxError.welcomeBoundaryProofMismatch
                }
                let cursor = ScopeSyncCursorPayload(createdAt: envelope.createdAtRaw, eventId: envelope.eventId)
                if Self.matchesWelcome(envelope, accountId: accountId, generation: generation, groupId: groupId, deviceId: deviceId) {
                    checkpoint.setApplyCursor(cursor)
                    checkpoint.fetchCreatedAt = nil; checkpoint.fetchEventId = nil
                    boundary = envelope
                    return
                }
                checkpoint.setFetchCursor(cursor)
            }
            if rows.count < 100 { checkpoint.fetchCreatedAt = nil; checkpoint.fetchEventId = nil }
            else { hasMore = true }
        }
        if hasMore { onContinuation?() }
        return boundary
    }

    func localJoinReceiptProof(accountId: String, scopeCid: String) throws -> LocalJoinReceiptProof? {
        try readAndWait { context in
            guard let receipt = try E2eeLocalJoinReceiptDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            ), receipt.epoch >= 0,
               let status = E2eeLocalJoinReceiptStatus(rawValue: receipt.status) else { return nil }
            return LocalJoinReceiptProof(
                commitHash: receipt.commitHash,
                epoch: UInt64(receipt.epoch),
                requestDeviceId: receipt.requestDeviceId,
                status: status
            )
        }
    }

    func finalizeLocalJoinReceipt(
        accountId: String,
        scopeCid: String,
        commitHash: Data,
        epoch: UInt64,
        deviceId: String
    ) throws {
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            guard let receipt = try E2eeLocalJoinReceiptDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            ) else { return }
            guard receipt.status == E2eeLocalJoinReceiptStatus.merged.rawValue,
                  receipt.commitHash == commitHash,
                  receipt.epoch == Int64(epoch),
                  receipt.requestDeviceId == deviceId else {
                throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: scopeCid)
            }
            receipt.status = E2eeLocalJoinReceiptStatus.finalized.rawValue
            context.delete(receipt)
        }
    }

    /// Atomically advances the exact external-commit cursor, records the installation's join
    /// boundary, and finalizes the matching receipt. The single transaction closes the crash
    /// window where an old implementation advanced a cursor before deleting its receipt.
    func finalizeExternalJoinCommit(
        accountId: String,
        scopeCid: String,
        envelope: E2eSyncEventEnvelope,
        commitHash: Data,
        epoch: UInt64,
        deviceId: String,
        requireReceipt: Bool
    ) throws {
        guard epoch <= UInt64(Int64.max) else {
            throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: envelope.eventId)
        }
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let pending = try E2eeInboxEventDTO.loadFirstPendingTimestampBucket(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            ).map { try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: $0.rawEnvelope) }
                .sorted(by: E2eSyncEventEnvelope.canonicalScopeSyncOrder)
            if let first = pending.first, first.eventId != envelope.eventId {
                throw E2eeDurableInboxError.outOfOrderApply(
                    expectedEventId: first.eventId,
                    actualEventId: envelope.eventId
                )
            }
            guard let event = try E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: envelope.eventId,
                context: context
            ), event.protocolCiphertextHash == commitHash,
               event.protocolTargetEpoch == Int64(epoch),
               event.mlsStatePersisted else {
                throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: envelope.eventId)
            }
            let receipt = try E2eeLocalJoinReceiptDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            )
            if let receipt {
                guard receipt.status == E2eeLocalJoinReceiptStatus.merged.rawValue,
                      receipt.commitHash == commitHash,
                      receipt.epoch == Int64(epoch),
                      receipt.requestDeviceId == deviceId else {
                    throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: envelope.eventId)
                }
                receipt.status = E2eeLocalJoinReceiptStatus.finalized.rawValue
                context.delete(receipt)
            } else if requireReceipt {
                throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: envelope.eventId)
            }
            guard let cid = try? ChannelId(cid: scopeCid),
                  let channel = context.channel(cid: cid) else {
                throw ClientError.Unexpected("Missing channel for external-join boundary.")
            }
            event.appliedAt = Date().bridgeDate
            event.failureCategory = nil
            channel.mlsFirstDecryptableEpoch = NSNumber(value: epoch)
            channel.mlsFirstDecryptableCursorCreatedAt = envelope.createdAt.bridgeDate
            channel.mlsFirstDecryptableCursorEventId = envelope.eventId
            let checkpoint = try E2eeSyncCheckpointDTO.loadOrCreate(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            )
            checkpoint.setApplyCursor(.init(createdAt: envelope.createdAtRaw, eventId: envelope.eventId))
            let repairs = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
            repairs.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND eventId == %@ AND resolvedAt == nil",
                accountId,
                scopeCid,
                envelope.eventId
            )
            try context.fetch(repairs).forEach { $0.resolvedAt = Date().bridgeDate }
        }
    }

    func localJoinBoundary(accountId: String, scopeCid: String) throws -> E2eSyncEventEnvelope? {
        try readAndWait { context in
            guard let cid = try? ChannelId(cid: scopeCid),
                  let channel = context.channel(cid: cid),
                  let eventId = channel.mlsFirstDecryptableCursorEventId,
                  let event = try E2eeInboxEventDTO.load(
                    accountId: accountId,
                    scopeCid: scopeCid,
                    eventId: eventId,
                    context: context
                  ) else { return nil }
            return try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: event.rawEnvelope)
        }
    }

    func discardLocalJoinReceipt(accountId: String, scopeCid: String, expected: LocalJoinReceiptProof? = nil) throws {
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            if let receipt = try E2eeLocalJoinReceiptDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            ) {
                if let expected {
                    guard receipt.commitHash == expected.commitHash,
                          UInt64(exactly: receipt.epoch) == expected.epoch,
                          receipt.requestDeviceId == expected.requestDeviceId,
                          receipt.status == expected.status.rawValue else {
                        throw ClientError.Unexpected("External join receipt changed before discard.")
                    }
                }
                context.delete(receipt)
            }
        }
    }

    /// Completes the only crash window between exact cursor advancement and receipt deletion.
    /// The event proof was written and validated before `markApplied`; therefore an applied row
    /// with the receipt's exact hash/epoch is sufficient to finish the already-proven transition.
    @discardableResult
    func finalizeAppliedLocalJoinReceiptIfPossible(
        accountId: String,
        scopeCid: String,
        installedWitness: InstalledJoinReceiptWitness? = nil
    ) throws -> Bool {
        var finalized = false
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            guard let receipt = try E2eeLocalJoinReceiptDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            ), receipt.status == E2eeLocalJoinReceiptStatus.merged.rawValue,
               receipt.epoch >= 0 else { return }
            let witnessMatches = installedWitness.map {
                $0.receipt.status == .merged && $0.receipt.commitHash == receipt.commitHash &&
                    $0.receipt.epoch == UInt64(receipt.epoch) &&
                    $0.receipt.requestDeviceId == receipt.requestDeviceId
            } ?? false
            let request = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            request.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND protocolCiphertextHash == %@ AND protocolTargetEpoch == %lld AND appliedAt != nil AND (mlsStatePersisted == YES OR (failureCategory == %@ AND %@ == YES))",
                accountId,
                scopeCid,
                receipt.commitHash as NSData,
                receipt.epoch,
                Self.supersededCommitCategory,
                NSNumber(value: witnessMatches)
            )
            request.fetchLimit = 1
            guard let event = try context.fetch(request).first,
                  let envelope = try? JSONDecoder.default.decode(
                    E2eSyncEventEnvelope.self,
                    from: event.rawEnvelope
                  ),
                  case let .protocol(protocolData) = envelope.event,
                  protocolData.type == .externalCommit,
                  protocolData.user.id == accountId,
                  protocolData.deviceId == receipt.requestDeviceId,
                  protocolData.epoch >= 0, UInt64(protocolData.epoch) == UInt64(receipt.epoch),
                  let commit = protocolData.commit,
                  Data(SHA256.hash(data: Data(commit))) == receipt.commitHash,
                  let cid = try? ChannelId(cid: scopeCid),
                  let channel = context.channel(cid: cid) else { return }
            if !event.mlsStatePersisted {
                guard witnessMatches, let witness = installedWitness,
                      protocolData.groupGeneration >= 0, UInt64(protocolData.groupGeneration) == witness.generation,
                      witness.generation == 0 || (witness.groupId != nil && protocolData.groupId.map({ Data($0) }) == witness.groupId),
                      event.failureCategory == Self.supersededCommitCategory else { return }
                // Older versions marked an already-installed own Commit historical once a
                // peer advanced the group. Recover its exact installation proof, without
                // replaying native state or changing either offline cursor.
                event.mlsStatePersisted = true
                event.failureCategory = nil
            }
            receipt.status = E2eeLocalJoinReceiptStatus.finalized.rawValue
            channel.mlsFirstDecryptableEpoch = NSNumber(value: receipt.epoch)
            channel.mlsFirstDecryptableCursorCreatedAt = envelope.createdAt.bridgeDate
            channel.mlsFirstDecryptableCursorEventId = envelope.eventId
            context.delete(receipt)
            finalized = true
        }
        return finalized
    }

    func markApplicationDispositionAndApplied(
        accountId: String,
        scopeCid: String,
        envelope: E2eSyncEventEnvelope,
        disposition: E2eeApplicationDisposition
    ) throws {
        try markApplicationDispositionsAndApplied(
            accountId: accountId,
            scopeCid: scopeCid,
            applications: [(envelope, disposition)]
        )
    }

    /// Commits a consecutive run of non-cryptographic application outcomes in one transaction.
    /// The caller caps runs at the scope-sync page size (100). Every row is still checked against
    /// the canonical pending order before the final cursor is advanced to the last envelope.
    func markApplicationDispositionsAndApplied(
        accountId: String,
        scopeCid: String,
        applications: [(E2eSyncEventEnvelope, E2eeApplicationDisposition)]
    ) throws {
        try markApplicationDispositionsAndAppliedInternal(
            accountId: accountId,
            scopeCid: scopeCid,
            applications: applications,
            markPersistenceCompleted: false
        )
    }

    /// Commits a batch of already-decrypted and provider-saved application events in one
    /// Core Data transaction (setting `plaintextPersisted`, `mlsStatePersisted`, `appliedAt`,
    /// resolving repairs, and advancing `applyCursor` after canonical prefix verification).
    func markDecryptedApplicationsAndApplied(
        accountId: String,
        scopeCid: String,
        applications: [E2eSyncEventEnvelope]
    ) throws {
        try markApplicationDispositionsAndAppliedInternal(
            accountId: accountId,
            scopeCid: scopeCid,
            applications: applications.map { ($0, .decrypted) },
            markPersistenceCompleted: true
        )
    }

    private func markApplicationDispositionsAndAppliedInternal(
        accountId: String,
        scopeCid: String,
        applications: [(E2eSyncEventEnvelope, E2eeApplicationDisposition)],
        markPersistenceCompleted: Bool
    ) throws {
        guard !applications.isEmpty else { return }
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let appliedAt = Date().bridgeDate
            let pendingFetch = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            pendingFetch.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND appliedAt == nil",
                accountId,
                scopeCid
            )
            pendingFetch.sortDescriptors = [
                NSSortDescriptor(keyPath: \E2eeInboxEventDTO.createdAt, ascending: true),
                NSSortDescriptor(keyPath: \E2eeInboxEventDTO.eventId, ascending: true),
            ]
            pendingFetch.fetchLimit = applications.count
            var candidateRows = try context.fetch(pendingFetch)
            if let lastDate = candidateRows.last?.createdAt {
                let tailBucket = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
                tailBucket.predicate = NSPredicate(
                    format: "accountId == %@ AND scopeCid == %@ AND appliedAt == nil AND createdAt == %@",
                    accountId,
                    scopeCid,
                    lastDate
                )
                let seenIds = Set(candidateRows.map(\.eventId))
                for row in try context.fetch(tailBucket) where !seenIds.contains(row.eventId) {
                    candidateRows.append(row)
                }
            }
            var rowById: [String: E2eeInboxEventDTO] = Dictionary(minimumCapacity: candidateRows.count)
            var canonicalPending: [E2eSyncEventEnvelope] = []
            canonicalPending.reserveCapacity(candidateRows.count)
            for row in candidateRows {
                rowById[row.eventId] = row
                let decoded = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: row.rawEnvelope)
                canonicalPending.append(decoded)
            }
            canonicalPending.sort(by: E2eSyncEventEnvelope.canonicalScopeSyncOrder)

            for (index, (envelope, disposition)) in applications.enumerated() {
                if index < canonicalPending.count {
                    let expected = canonicalPending[index]
                    if expected.eventId != envelope.eventId {
                        throw E2eeDurableInboxError.outOfOrderApply(
                            expectedEventId: expected.eventId,
                            actualEventId: envelope.eventId
                        )
                    }
                }
                let loadedEvent: E2eeInboxEventDTO?
                if let cached = rowById[envelope.eventId] {
                    loadedEvent = cached
                } else {
                    loadedEvent = try E2eeInboxEventDTO.load(
                        accountId: accountId,
                        scopeCid: scopeCid,
                        eventId: envelope.eventId,
                        context: context
                    )
                }
                guard let event = loadedEvent else {
                    throw E2eeDurableInboxError.eventNotFound(eventId: envelope.eventId)
                }
                if markPersistenceCompleted {
                    event.plaintextPersisted = true
                    event.mlsStatePersisted = true
                }
                event.applicationDisposition = disposition.rawValue
                event.appliedAt = appliedAt
                event.failureCategory = nil
            }

            let checkpoint = try E2eeSyncCheckpointDTO.loadOrCreate(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            )
            if let last = applications.last?.0 {
                checkpoint.setApplyCursor(.init(createdAt: last.createdAtRaw, eventId: last.eventId))
            }

            let repairs = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
            repairs.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND eventId IN %@ AND resolvedAt == nil",
                accountId,
                scopeCid,
                applications.map { $0.0.eventId }
            )
            try context.fetch(repairs).forEach { $0.resolvedAt = appliedAt }
        }
    }

    /// Commits durable inbox application dispositions, terminal failure repair records, apply
    /// cursors, and Option A `MessageDTO.e2eeTerminalState = .terminalUnavailable` updates across
    /// ALL scopes in a Stage B micro-batch inside ONE single Core Data `writeAndWait` transaction.
    func markBatchScopesApplied(
        accountId: String,
        scopes: [BatchScopeApplyInput],
        terminalMessageIds: Set<MessageId> = []
    ) -> [String: Error] {
        let nonEmptyScopes = scopes.filter { !$0.entries.isEmpty }
        guard !nonEmptyScopes.isEmpty || !terminalMessageIds.isEmpty else { return [:] }

        var errorsByScope: [String: Error] = [:]
        do {
            try database.writeAndWait { context in
                guard let context = context as? NSManagedObjectContext else {
                    throw ClientError.Unexpected("Core Data writer context is unavailable.")
                }
                let appliedAt = Date().bridgeDate

                for scopeInput in nonEmptyScopes {
                    let scopeCid = scopeInput.scopeCid
                    let orderedEntries = scopeInput.entries
                    do {
                        let pendingFetch = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
                        pendingFetch.predicate = NSPredicate(
                            format: "accountId == %@ AND scopeCid == %@ AND appliedAt == nil",
                            accountId,
                            scopeCid
                        )
                        pendingFetch.sortDescriptors = [
                            NSSortDescriptor(keyPath: \E2eeInboxEventDTO.createdAt, ascending: true),
                            NSSortDescriptor(keyPath: \E2eeInboxEventDTO.eventId, ascending: true),
                        ]
                        pendingFetch.fetchLimit = orderedEntries.count
                        var candidateRows = try context.fetch(pendingFetch)
                        if let lastDate = candidateRows.last?.createdAt {
                            let tailBucket = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
                            tailBucket.predicate = NSPredicate(
                                format: "accountId == %@ AND scopeCid == %@ AND appliedAt == nil AND createdAt == %@",
                                accountId,
                                scopeCid,
                                lastDate
                            )
                            let seenIds = Set(candidateRows.map(\.eventId))
                            for row in try context.fetch(tailBucket) where !seenIds.contains(row.eventId) {
                                candidateRows.append(row)
                            }
                        }

                        var rowById: [String: E2eeInboxEventDTO] = Dictionary(minimumCapacity: candidateRows.count)
                        var canonicalPending: [E2eSyncEventEnvelope] = []
                        canonicalPending.reserveCapacity(candidateRows.count)
                        for row in candidateRows {
                            rowById[row.eventId] = row
                            let decoded = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: row.rawEnvelope)
                            canonicalPending.append(decoded)
                        }
                        canonicalPending.sort(by: E2eSyncEventEnvelope.canonicalScopeSyncOrder)

                        // Validate order & load any missing rows BEFORE mutating any row for this scope.
                        var resolvedRows: [E2eeInboxEventDTO] = []
                        resolvedRows.reserveCapacity(orderedEntries.count)
                        for (index, entry) in orderedEntries.enumerated() {
                            let env = entry.envelope
                            if index < canonicalPending.count {
                                let expected = canonicalPending[index]
                                if expected.eventId != env.eventId {
                                    throw E2eeDurableInboxError.outOfOrderApply(
                                        expectedEventId: expected.eventId,
                                        actualEventId: env.eventId
                                    )
                                }
                            }
                            let loadedEvent: E2eeInboxEventDTO?
                            if let cached = rowById[env.eventId] {
                                loadedEvent = cached
                            } else {
                                loadedEvent = try E2eeInboxEventDTO.load(
                                    accountId: accountId,
                                    scopeCid: scopeCid,
                                    eventId: env.eventId,
                                    context: context
                                )
                            }
                            guard let event = loadedEvent else {
                                throw E2eeDurableInboxError.eventNotFound(eventId: env.eventId)
                            }
                            resolvedRows.append(event)
                        }

                        var decryptedEventIds: [String] = []
                        decryptedEventIds.reserveCapacity(orderedEntries.count)

                        for (index, entry) in orderedEntries.enumerated() {
                            let event = resolvedRows[index]
                            switch entry {
                            case .decrypted(let env):
                                event.plaintextPersisted = true
                                event.mlsStatePersisted = true
                                event.applicationDisposition = E2eeApplicationDisposition.decrypted.rawValue
                                event.appliedAt = appliedAt
                                event.failureCategory = nil
                                decryptedEventIds.append(env.eventId)
                            case .terminalFailed(let env, let category, let details):
                                event.failureCategory = category
                                event.appliedAt = appliedAt
                                E2eeRepairIssueDTO.create(
                                    accountId: accountId,
                                    scopeCid: scopeCid,
                                    eventId: env.eventId,
                                    category: category,
                                    details: details,
                                    context: context
                                )
                            }
                        }

                        if let last = orderedEntries.last?.envelope {
                            let checkpoint = try E2eeSyncCheckpointDTO.loadOrCreate(
                                accountId: accountId,
                                scopeCid: scopeCid,
                                context: context
                            )
                            checkpoint.setApplyCursor(.init(createdAt: last.createdAtRaw, eventId: last.eventId))
                        }

                        if !decryptedEventIds.isEmpty {
                            let repairs = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
                            repairs.predicate = NSPredicate(
                                format: "accountId == %@ AND scopeCid == %@ AND eventId IN %@ AND resolvedAt == nil",
                                accountId,
                                scopeCid,
                                decryptedEventIds
                            )
                            try context.fetch(repairs).forEach { $0.resolvedAt = appliedAt }
                        }
                    } catch {
                        errorsByScope[scopeCid] = error
                    }
                }

                if !terminalMessageIds.isEmpty {
                    let messages = try MessageDTO.load(ids: terminalMessageIds, context: context)
                    var newestTerminalByChannelCid: [String: MessageDTO] = [:]
                    for (_, dto) in messages {
                        guard dto.encryptedData != nil,
                              dto.decryptedMessage == nil,
                              dto.deletedAt == nil,
                              !dto.isHardDeleted,
                              dto.type != MessageType.deleted.rawValue else { continue }
                        if dto.e2eeTerminalState != .terminalUnavailable {
                            dto.e2eeTerminalState = .terminalUnavailable
                            dto.prepareDefaultSortKeyIfNeeded()
                            if let channel = dto.channel,
                               MessageDTO.isEligibleChannelPreview(dto, cid: channel.cid, context: context) {
                                let existing = newestTerminalByChannelCid[channel.cid]
                                let candidateDate = (dto.locallyCreatedAt ?? dto.createdAt).bridgeDate
                                let existingDate = existing.map { ($0.locallyCreatedAt ?? $0.createdAt).bridgeDate } ?? .distantPast
                                if candidateDate >= existingDate {
                                    newestTerminalByChannelCid[channel.cid] = dto
                                }
                            }
                        }
                    }
                    for (_, newest) in newestTerminalByChannelCid {
                        context.promoteChannelPreviewIfNewer(newest)
                    }
                }
            }
        } catch {
            for scopeInput in nonEmptyScopes where errorsByScope[scopeInput.scopeCid] == nil {
                errorsByScope[scopeInput.scopeCid] = error
            }
        }
        return errorsByScope
    }

    /// Normalizes legacy repair rows after a verified join epoch becomes available. Raw envelopes
    /// and timeline messages remain untouched; only pre-join application classification changes.
    func normalizePreJoinHistoricalApplications(
        accountId: String,
        scopeCid: String,
        firstDecryptableEpoch: Int64,
        joinBoundary: E2eSyncEventEnvelope? = nil
    ) throws {
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let request = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            request.predicate = NSPredicate(format: "accountId == %@ AND scopeCid == %@", accountId, scopeCid)
            request.fetchBatchSize = 100
            let resolvedAt = Date().bridgeDate
            for event in try context.fetch(request) {
                // Never downgrade an already-decrypted historical event during retained-group resync.
                if event.applicationDisposition == E2eeApplicationDisposition.decrypted.rawValue {
                    continue
                }
                guard let envelope = try? JSONDecoder.default.decode(
                    E2eSyncEventEnvelope.self,
                    from: event.rawEnvelope
                ), case .application(let application) = envelope.event,
                   !application.isSystemMessage else { continue }
                let beforeVerifiedBoundary = joinBoundary.map {
                    E2eSyncEventEnvelope.canonicalScopeSyncOrder(envelope, $0)
                } ?? false
                let beforeEpochOnlyBoundary: Bool
                if joinBoundary == nil, let messageEpoch = application.mlsEpoch {
                    beforeEpochOnlyBoundary = messageEpoch < firstDecryptableEpoch
                } else {
                    beforeEpochOnlyBoundary = false
                }
                guard beforeVerifiedBoundary || beforeEpochOnlyBoundary else { continue }
                event.applicationDisposition = E2eeApplicationDisposition.preJoinHistorical.rawValue
                event.failureCategory = nil

                let repairs = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
                repairs.predicate = NSPredicate(
                    format: "accountId == %@ AND scopeCid == %@ AND eventId == %@ AND resolvedAt == nil",
                    accountId,
                    scopeCid,
                    event.eventId
                )
                try context.fetch(repairs).forEach { $0.resolvedAt = resolvedAt }
            }
        }
    }

    func loadApplicationEvents(
        accountId: String,
        scopeCid: String,
        disposition: E2eeApplicationDisposition
    ) throws -> [E2eSyncEventEnvelope] {
        try readAndWait { context in
            let request = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            request.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND applicationDisposition == %@",
                accountId,
                scopeCid,
                disposition.rawValue
            )
            request.sortDescriptors = [
                NSSortDescriptor(keyPath: \E2eeInboxEventDTO.createdAt, ascending: true),
                NSSortDescriptor(keyPath: \E2eeInboxEventDTO.eventId, ascending: true)
            ]
            request.fetchBatchSize = 100
            return try context.fetch(request).map {
                try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: $0.rawEnvelope)
            }
        }.sorted(by: E2eSyncEventEnvelope.canonicalScopeSyncOrder)
    }

    func updateAppliedApplicationDisposition(
        accountId: String,
        scopeCid: String,
        eventId: String,
        disposition: E2eeApplicationDisposition
    ) throws {
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            guard let event = try E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: eventId,
                context: context
            ), event.appliedAt != nil else {
                throw E2eeDurableInboxError.eventNotFound(eventId: eventId)
            }
            event.applicationDisposition = disposition.rawValue
            event.failureCategory = nil
            let request = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
            request.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND eventId == %@ AND resolvedAt == nil",
                accountId,
                scopeCid,
                eventId
            )
            let resolvedAt = Date().bridgeDate
            try context.fetch(request).forEach { $0.resolvedAt = resolvedAt }
        }
    }

    private func updateLocalJoinReceipt(
        accountId: String,
        scopeCid: String,
        update: (E2eeLocalJoinReceiptDTO, DBDate) throws -> Void
    ) throws {
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            guard let receipt = try E2eeLocalJoinReceiptDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            ) else {
                throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: scopeCid)
            }
            let now = Date().bridgeDate
            try update(receipt, now)
            receipt.updatedAt = now
        }
    }

    /// Persists the exact commit ciphertext hash and target epoch before OpenMLS processes the
    /// commit. Together with single-writer ordering, this marker proves which durable event may
    /// have advanced the provider if the process dies before the completion marker is written.
    func markCommitProofPersisted(
        accountId: String,
        scopeCid: String,
        eventId: String,
        ciphertextHash: Data,
        targetEpoch: UInt64
    ) throws {
        guard targetEpoch <= UInt64(Int64.max) else {
            throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: eventId)
        }
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            guard let event = try E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: eventId,
                context: context
            ) else {
                throw E2eeDurableInboxError.eventNotFound(eventId: eventId)
            }
            let storedEpoch = Int64(targetEpoch)
            if let existingHash = event.protocolCiphertextHash,
               existingHash != ciphertextHash {
                throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: eventId)
            }
            if event.protocolTargetEpoch >= 0,
               event.protocolTargetEpoch != storedEpoch {
                throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: eventId)
            }
            event.protocolCiphertextHash = ciphertextHash
            event.protocolTargetEpoch = storedEpoch
        }
    }

    func markCommitStatePersisted(
        accountId: String,
        scopeCid: String,
        eventId: String,
        ciphertextHash: Data,
        targetEpoch: UInt64
    ) throws {
        guard targetEpoch <= UInt64(Int64.max) else {
            throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: eventId)
        }
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            guard let event = try E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: eventId,
                context: context
            ) else {
                throw E2eeDurableInboxError.eventNotFound(eventId: eventId)
            }
            guard event.protocolCiphertextHash == ciphertextHash,
                  event.protocolTargetEpoch == Int64(targetEpoch) else {
                throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: eventId)
            }
            event.mlsStatePersisted = true
        }
    }

    /// Atomically finalizes a historical commit whose target epoch is lower than the provider's
    /// current epoch. The exact event/hash/target remain durable for audit and duplicate checking,
    /// but `mlsStatePersisted` is not promoted: the SDK is explicitly recording that this event
    /// was superseded, not claiming that these exact bytes advanced OpenMLS.
    ///
    /// Applying the event and advancing its exact cursor in the same Core Data transaction makes
    /// relaunch idempotent and releases legacy/migration events that predate commit proof storage.
    func markCommitSuperseded(
        accountId: String,
        scopeCid: String,
        envelope: E2eSyncEventEnvelope,
        ciphertextHash: Data,
        targetEpoch: UInt64
    ) throws {
        guard targetEpoch <= UInt64(Int64.max) else {
            throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: envelope.eventId)
        }
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            guard let event = try E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: envelope.eventId,
                context: context
            ) else {
                throw E2eeDurableInboxError.eventNotFound(eventId: envelope.eventId)
            }

            let canonicalStoredEnvelope = try E2eeWireJSONCanonicalizer.canonicalizeJSONData(
                event.rawEnvelope
            )
            guard canonicalStoredEnvelope == envelope.rawEnvelope else {
                throw E2eeDurableInboxError.duplicateEventPayloadMismatch(eventId: envelope.eventId)
            }
            if event.rawEnvelope != canonicalStoredEnvelope {
                event.rawEnvelope = canonicalStoredEnvelope
            }

            let storedEpoch = Int64(targetEpoch)
            if let existingHash = event.protocolCiphertextHash,
               existingHash != ciphertextHash {
                throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: envelope.eventId)
            }
            if event.protocolTargetEpoch >= 0,
               event.protocolTargetEpoch != storedEpoch {
                throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: envelope.eventId)
            }

            // A repeated call for the same finalized row is an idempotent no-op. Do not move the
            // apply cursor backwards if later events have already completed.
            if event.appliedAt == nil {
                let pendingEnvelopes = try E2eeInboxEventDTO.loadFirstPendingTimestampBucket(
                    accountId: accountId,
                    scopeCid: scopeCid,
                    context: context
                ).map { try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: $0.rawEnvelope) }
                if let firstPending = pendingEnvelopes.sorted(
                    by: E2eSyncEventEnvelope.canonicalScopeSyncOrder
                ).first,
                   firstPending.eventId != envelope.eventId {
                    throw E2eeDurableInboxError.outOfOrderApply(
                        expectedEventId: firstPending.eventId,
                        actualEventId: envelope.eventId
                    )
                }

                event.protocolCiphertextHash = ciphertextHash
                event.protocolTargetEpoch = storedEpoch
                event.failureCategory = Self.supersededCommitCategory
                event.appliedAt = Date().bridgeDate
                let checkpoint = try E2eeSyncCheckpointDTO.loadOrCreate(
                    accountId: accountId,
                    scopeCid: scopeCid,
                    context: context
                )
                checkpoint.setApplyCursor(
                    ScopeSyncCursorPayload(
                        createdAt: envelope.createdAtRaw,
                        eventId: envelope.eventId
                    )
                )
            } else {
                guard event.failureCategory == Self.supersededCommitCategory,
                      event.protocolCiphertextHash == ciphertextHash,
                      event.protocolTargetEpoch == storedEpoch else {
                    throw E2eeDurableInboxError.protocolCommitProofMismatch(eventId: envelope.eventId)
                }
            }

            let repairRequest = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
            repairRequest.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND eventId == %@ AND resolvedAt == nil",
                accountId,
                scopeCid,
                envelope.eventId
            )
            let resolvedAt = Date().bridgeDate
            try context.fetch(repairRequest).forEach { $0.resolvedAt = resolvedAt }
        }
    }

    /// Commits local removal cleanup and the user-scoped removal cursor in one Core Data
    /// transaction. MLS groups are deleted before this method is called because the OpenMLS
    /// provider is a separate database. If this transaction fails, the cursor remains unchanged
    /// and the server page is replayed; group deletion and these Core Data deletes are idempotent.
    func commitRemovedPage(
        accountId: String,
        channelCids: Set<ChannelId>,
        scopeCids: Set<String>,
        removalBoundaries: [String: ScopeSyncCursorPayload],
        nextCursor: RemovedSyncCursorPayload,
        retiredGroups: [ChannelId: Date] = [:],
        retiredBoundaries: [String: ScopeSyncCursorPayload] = [:]
    ) throws {
        guard Set(removalBoundaries.keys) == scopeCids else {
            throw E2eeDurableInboxError.invalidRemovedPagination
        }
        try database.writeAndWait { session in
            guard let context = session as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }

            session.removeChannels(cids: channelCids)

            for (cid, removedAt) in retiredGroups where !channelCids.contains(cid) {
                if let channel = session.channel(cid: cid),
                   let joinedAt = channel.mlsGroupJoinedAt?.bridgeDate, joinedAt <= removedAt {
                    channel.mlsGroupJoinedAt = nil
                    channel.mlsFirstDecryptableEpoch = nil
                    channel.mlsFirstDecryptableCursorCreatedAt = nil
                    channel.mlsFirstDecryptableCursorEventId = nil
                }
                // Drop only unapplied envelopes from the old membership. The pending invitation
                // and any already-queued successor Welcome remain durable.
                let stale = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
                stale.predicate = NSPredicate(
                    format: "accountId == %@ AND scopeCid == %@ AND appliedAt == nil AND createdAt < %@",
                    accountId, cid.rawValue, removedAt as NSDate
                )
                try context.fetch(stale).forEach(context.delete)

                // Advance pre-removal cursors monotonically to the removal boundary so stale
                // pre-removal pages are not replayed while any already-fetched successor Welcome
                // at or after the boundary remains intact.
                if let boundary = retiredBoundaries[cid.rawValue] {
                    let checkpoint = try E2eeSyncCheckpointDTO.loadOrCreate(
                        accountId: accountId,
                        scopeCid: cid.rawValue,
                        context: context
                    )
                    if let existingFetch = checkpoint.fetchCursor {
                        if boundary.isStrictlyAfter(existingFetch) {
                            checkpoint.setFetchCursor(boundary)
                        }
                    } else {
                        checkpoint.setFetchCursor(boundary)
                    }
                    if let existingApply = checkpoint.applyCursor {
                        if boundary.isStrictlyAfter(existingApply) {
                            checkpoint.setApplyCursor(boundary)
                        }
                    } else {
                        checkpoint.setApplyCursor(boundary)
                    }
                    let repairRequest = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
                    repairRequest.predicate = NSPredicate(
                        format: "accountId == %@ AND scopeCid == %@",
                        accountId,
                        cid.rawValue
                    )
                    try context.fetch(repairRequest).forEach(context.delete)
                }
            }

            if !scopeCids.isEmpty {
                let inboxRequest = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
                inboxRequest.predicate = NSPredicate(
                    format: "accountId == %@ AND scopeCid IN %@",
                    accountId,
                    Array(scopeCids)
                )
                try context.fetch(inboxRequest).forEach(context.delete)

                // Local wall-clock time or another scope's page tail can skip a concurrent
                // re-add Welcome. Preserve each authoritative removal boundary atomically.
                for (cid, boundary) in removalBoundaries {
                    let checkpoint = try E2eeSyncCheckpointDTO.loadOrCreate(accountId: accountId, scopeCid: cid, context: context)
                    checkpoint.setFetchCursor(boundary)
                    checkpoint.setApplyCursor(boundary)
                }

                let repairRequest = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
                repairRequest.predicate = NSPredicate(
                    format: "accountId == %@ AND scopeCid IN %@",
                    accountId,
                    Array(scopeCids)
                )
                try context.fetch(repairRequest).forEach(context.delete)
            }

            let removedCheckpoint = try E2eeSyncCheckpointDTO.loadOrCreate(
                accountId: accountId,
                scopeCid: E2eeSyncCheckpointDTO.removedScope,
                context: context
            )
            removedCheckpoint.setRemovedCursor(nextCursor)
        }
    }

    /// Records that the plaintext-first application-message transaction and the following MLS
    /// provider save both completed. This marker is diagnostic/recovery proof; cursor movement
    /// still happens only in `markApplied`.
    func markApplicationPersistenceCompleted(
        accountId: String,
        scopeCid: String,
        eventId: String
    ) throws {
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            guard let event = try E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: eventId,
                context: context
            ) else {
                throw E2eeDurableInboxError.eventNotFound(eventId: eventId)
            }
            event.plaintextPersisted = true
            event.mlsStatePersisted = true
        }
    }

    /// An old client could acknowledge an unsupported caption event without materializing it.
    /// Read only that retained failure, bound to the current canonical ciphertext. This does
    /// not rewind or advance either cursor, and never admits an unseen realtime ciphertext.
    func skippedCaptionUpdate(accountId: String, scopeCid: String, messageId: String,
                              ciphertext: Data) throws -> E2eSyncEventEnvelope? {
        var result: E2eSyncEventEnvelope?
        try database.writeAndWait { session in
            guard let context = session as? NSManagedObjectContext,
                  let current = session.message(id: messageId), current.encryptedData == ciphertext,
                  current.channel?.cid == scopeCid else { return }
            let request = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            request.predicate = NSPredicate(format: "accountId == %@ AND scopeCid == %@ AND appliedAt != nil AND failureCategory == %@",
                accountId, scopeCid, "metadata_unsupported_event")
            request.sortDescriptors = [NSSortDescriptor(keyPath: \E2eeInboxEventDTO.createdAt, ascending: false),
                                       NSSortDescriptor(keyPath: \E2eeInboxEventDTO.eventId, ascending: false)]
            request.fetchLimit = 32
            while result == nil {
                let batch = try context.fetch(request)
                for row in batch {
                    let envelope = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: row.rawEnvelope)
                    guard case .messageUpdated(let update) = envelope.event,
                          update.message.id == messageId,
                          update.message.encryptedData.map({ Data($0) }) == ciphertext,
                          update.cid == nil || update.cid?.rawValue == scopeCid else { continue }
                    result = envelope
                    break
                }
                if batch.count < request.fetchLimit { break }
                request.fetchOffset += batch.count
            }
        }
        return result
    }

    /// A bounded materialization repair set for legacy acknowledged caption failures.
    /// Canonical rows and both cursors are read-only; superseded versions are never returned.
    func skippedCaptionUpdates(accountId: String, scopeCid: String, limit: Int = 32) throws -> [E2eSyncEventEnvelope] {
        var result: [E2eSyncEventEnvelope] = []
        try database.writeAndWait { session in
            guard let context = session as? NSManagedObjectContext else { return }
            let request = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            request.predicate = NSPredicate(format: "accountId == %@ AND scopeCid == %@ AND appliedAt != nil AND failureCategory == %@",
                accountId, scopeCid, "metadata_unsupported_event")
            request.sortDescriptors = [NSSortDescriptor(keyPath: \E2eeInboxEventDTO.createdAt, ascending: false),
                                       NSSortDescriptor(keyPath: \E2eeInboxEventDTO.eventId, ascending: false)]
            request.fetchLimit = 32
            var seen: Set<String> = []
            while result.count < limit {
                let batch = try context.fetch(request)
                for row in batch {
                    let event = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: row.rawEnvelope)
                    guard case .messageUpdated(let update) = event.event,
                          let bytes = update.message.encryptedData,
                          update.cid == nil || update.cid?.rawValue == scopeCid,
                          let current = session.message(id: update.message.id), current.channel?.cid == scopeCid,
                          current.encryptedData == Data(bytes),
                          current.decryptedMessage?.ciphertextHash != Data(SHA256.hash(data: Data(bytes))),
                          seen.insert(update.message.id).inserted else { continue }
                    result.append(event)
                    if result.count == limit { break }
                }
                if batch.count < request.fetchLimit { break }
                request.fetchOffset += batch.count
            }
        }
        return result
    }

    /// Clear only the retained repair flag after the same proof required by normal apply.
    /// The historical acknowledgement and both composite cursors remain untouched.
    func markSkippedCaptionUpdateRepaired(accountId: String, scopeCid: String,
                                         envelope: E2eSyncEventEnvelope) throws {
        try database.writeAndWait { session in
            guard let context = session as? NSManagedObjectContext,
                  case .messageUpdated(let update) = envelope.event,
                  let bytes = update.message.encryptedData,
                  let event = try E2eeInboxEventDTO.load(accountId: accountId, scopeCid: scopeCid,
                      eventId: envelope.eventId, context: context), event.appliedAt != nil,
                  event.failureCategory == "metadata_unsupported_event",
                  try E2eeWireJSONCanonicalizer.canonicalizeJSONData(event.rawEnvelope) == envelope.rawEnvelope else {
                throw E2eeDurableInboxError.captionUpdateProofMissing(messageId: "retained-edit")
            }
            try Self.validateCaptionUpdateProof(update, bytes: bytes, scopeCid: scopeCid, context: context)
            event.failureCategory = nil
        }
    }

    private static func validateCaptionUpdateProof(_ update: MessageUpdatedSyncData, bytes: [UInt8],
                                                   scopeCid: String, context: NSManagedObjectContext) throws {
        let cipher = Data(bytes)
        guard let row = context.message(id: update.message.id), row.encryptedData == cipher,
              row.channel?.cid == scopeCid || update.cid?.rawValue == row.channel?.cid || update.message.cid?.rawValue == row.channel?.cid,
              let decoded = row.decryptedMessage,
              decoded.ciphertextHash == Data(SHA256.hash(data: cipher)),
              let payload = try? decoded.asPayload() else {
            throw E2eeDurableInboxError.captionUpdateProofMissing(messageId: update.message.id)
        }
        let expected = update.message.e2eeReceivedEnvelope
        if expected.requiresAAD {
            guard let metadata = payload.authenticatedMetadata,
                  metadata.forwardCid == expected.forwardCid,
                  metadata.forwardMessageId == expected.forwardMessageId,
                  metadata.forwardParentCid == expected.forwardParentCid,
                  metadata.attachmentIds == (try E2eeMessageAADV1.canonicalAttachmentIds(expected.attachmentIds)) else {
                throw E2eeDurableInboxError.captionUpdateProofMissing(messageId: update.message.id)
            }
            try payload.e2eeAttachments.verifyCanonicalAttachmentIds(expected.attachmentIds)
        }
    }

    /// Historical encrypted edits cannot produce plaintext on an installation that joined
    /// later. Classify only against its verified join epoch and current MLS generation.
    /// This read is advisory; markApplied repeats it inside the cursor transaction.
    func isPreJoinEncryptedUpdate(
        accountId: String, scopeCid: String, envelope: E2eSyncEventEnvelope, generation: Int
    ) throws -> Bool {
        try readAndWait { context in
            try Self.isPreJoinEncryptedUpdate(accountId: accountId, scopeCid: scopeCid,
                envelope: envelope, generation: generation, context: context)
        }
    }

    private static func isPreJoinEncryptedUpdate(
        accountId: String, scopeCid: String, envelope: E2eSyncEventEnvelope,
        generation: Int, context: NSManagedObjectContext
    ) throws -> Bool {
        guard generation >= 0,
              case .messageUpdated(let update) = envelope.event,
              update.message.encryptedData != nil,
              update.message.groupGeneration == generation,
              let epoch = update.message.mlsEpoch, epoch >= 0,
              let cid = try? ChannelId(cid: scopeCid),
              let channel = context.channel(cid: cid),
              let firstEpoch = channel.mlsFirstDecryptableEpoch?.int64Value,
              firstEpoch > epoch else { return false }
        // A retained exact boundary fences the fallback epoch-only classification.
        // Legacy/Welcome stores without that pointer use the same verified epoch
        // as application-history classification; never guess from the live head.
        if let boundaryId = channel.mlsFirstDecryptableCursorEventId {
            guard let boundary = try E2eeInboxEventDTO.load(accountId: accountId,
                    scopeCid: scopeCid, eventId: boundaryId, context: context),
                  boundary.appliedAt != nil,
                  case .protocol(let data) = try JSONDecoder.default.decode(
                    E2eSyncEventEnvelope.self, from: boundary.rawEnvelope).event,
                  data.groupGeneration == generation else { return false }
            let exact = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: boundary.rawEnvelope)
            return E2eSyncEventEnvelope.canonicalScopeSyncOrder(envelope, exact)
        }
        return true
    }

    /// Discard a declined or superseded Welcome without recording it as installed or applied.
    func discardUnappliedWelcomes(accountId: String, scopeCid: String, through date: Date, eventId: String? = nil) throws {
        try database.writeAndWait { session in
            guard let context = session as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let request = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            var predicates = [NSPredicate(format: "accountId == %@ AND scopeCid == %@ AND appliedAt == nil",
                accountId, scopeCid)]
            if let eventId {
                predicates.append(NSPredicate(format: "eventId == %@", eventId))
            } else {
                predicates.append(NSPredicate(format: "createdAt <= %@", date as NSDate))
            }
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
            for row in try context.fetch(request) {
                let envelope = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: row.rawEnvelope)
                if case .protocol(let data) = envelope.event, data.type == .welcome {
                    context.delete(row)
                }
            }
        }
    }

    func unappliedWelcomeEventIds(accountId: String, scopeCid: String) throws -> Set<String> {
        try readAndWait { context in
            let request = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            request.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND appliedAt == nil",
                accountId, scopeCid
            )
            var ids = Set<String>()
            for row in try context.fetch(request) {
                let envelope = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: row.rawEnvelope)
                if case .protocol(let data) = envelope.event, data.type == .welcome {
                    ids.insert(row.eventId)
                }
            }
            return ids
        }
    }

    func discardUnappliedWelcomes(accountId: String, scopeCid: String, eventIds: Set<String>) throws {
        guard !eventIds.isEmpty else { return }
        try database.writeAndWait { session in
            guard let context = session as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let request = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            request.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND appliedAt == nil AND eventId IN %@",
                accountId, scopeCid, Array(eventIds)
            )
            for row in try context.fetch(request) {
                let envelope = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: row.rawEnvelope)
                if case .protocol(let data) = envelope.event, data.type == .welcome {
                    context.delete(row)
                }
            }
        }
    }

    /// Reopens protocol commits strictly newer than an installed Welcome that were
    /// previously marked applied without mutating MLS state (`mlsStatePersisted == false`,
    /// e.g. an out-of-order realtime commit skipped as `group_missing` before Welcome sync).
    func reopenSkippedCommitsAfterWelcome(
        accountId: String,
        scopeCid: String,
        welcomeCreatedAt: Date,
        welcomeEventId: String
    ) throws {
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let request = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(format: "accountId == %@ AND scopeCid == %@", accountId, scopeCid),
                NSPredicate(format: "appliedAt != nil"),
                NSPredicate(format: "mlsStatePersisted == NO"),
                NSPredicate(format: "createdAt >= %@", welcomeCreatedAt as NSDate)
            ])
            for row in try context.fetch(request) {
                let envelope = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: row.rawEnvelope)
                let isStrictlyAfter = envelope.createdAt > welcomeCreatedAt
                    || (envelope.createdAt == welcomeCreatedAt && envelope.eventId > welcomeEventId)
                guard isStrictlyAfter else { continue }
                if case .protocol(let data) = envelope.event,
                   data.type == .commit || data.type == .externalCommit {
                    row.appliedAt = nil
                    row.failureCategory = nil
                }
            }
        }
    }

    /// Advances the apply cursor only after complete durable event proof.
    func markApplied(
        accountId: String,
        scopeCid: String,
        envelope: E2eSyncEventEnvelope,
        preservingFailure: Bool = false,
        installedWelcomeDeviceId: String? = nil,
        preJoinEncryptedUpdateGeneration: Int? = nil,
        allowUnrecoverableCryptoFailure: Bool = false
    ) throws {
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let pendingEnvelopes = try E2eeInboxEventDTO.loadFirstPendingTimestampBucket(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            ).map { try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: $0.rawEnvelope) }
            if let firstPending = pendingEnvelopes.sorted(
                by: E2eSyncEventEnvelope.canonicalScopeSyncOrder
            ).first,
               firstPending.eventId != envelope.eventId {
                throw E2eeDurableInboxError.outOfOrderApply(
                    expectedEventId: firstPending.eventId,
                    actualEventId: envelope.eventId
                )
            }
            guard let event = try E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: envelope.eventId,
                context: context
            ) else {
                throw E2eeDurableInboxError.eventNotFound(eventId: envelope.eventId)
            }
            let canonicalStoredEnvelope = try E2eeWireJSONCanonicalizer.canonicalizeJSONData(
                event.rawEnvelope
            )
            guard canonicalStoredEnvelope == envelope.rawEnvelope else {
                throw E2eeDurableInboxError.duplicateEventPayloadMismatch(eventId: envelope.eventId)
            }
            if event.rawEnvelope != canonicalStoredEnvelope {
                event.rawEnvelope = canonicalStoredEnvelope
            }

            if let generation = preJoinEncryptedUpdateGeneration {
                guard try Self.isPreJoinEncryptedUpdate(accountId: accountId, scopeCid: scopeCid,
                    envelope: envelope, generation: generation, context: context) else {
                    throw E2eeDurableInboxError.captionUpdateProofMissing(messageId: envelope.eventId)
                }
                // Retain the exact encrypted event. No message/cache/provider mutation or
                // plaintext claim accompanies this terminal history disposition.
                event.applicationDisposition = E2eeApplicationDisposition.preJoinHistorical.rawValue
            } else if case .messageUpdated(let update) = envelope.event,
                      let bytes = update.message.encryptedData {
                if !(preservingFailure && allowUnrecoverableCryptoFailure) {
                    try Self.validateCaptionUpdateProof(update, bytes: bytes, scopeCid: scopeCid, context: context)
                }
            }

            event.appliedAt = Date().bridgeDate
            if !preservingFailure {
                event.failureCategory = nil
            }
            if !preservingFailure, let deviceId = installedWelcomeDeviceId,
               case .protocol(let data) = envelope.event, data.type == .welcome,
               let generation = UInt64(exactly: data.groupGeneration), generation > 0,
               let groupId = data.groupId.map({ Data($0) }),
               Self.matchesWelcome(envelope, accountId: accountId, generation: generation, groupId: groupId, deviceId: deviceId) {
                let key = try Self.welcomeBoundaryScope(accountId: accountId, scopeCid: scopeCid,
                    generation: generation, groupId: groupId, deviceId: deviceId)
                let pointer = try E2eeSyncCheckpointDTO.loadOrCreate(accountId: accountId, scopeCid: key, context: context)
                pointer.setApplyCursor(.init(createdAt: envelope.createdAtRaw, eventId: envelope.eventId))
                pointer.fetchCreatedAt = nil; pointer.fetchEventId = nil
            }
            let checkpoint = try E2eeSyncCheckpointDTO.loadOrCreate(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            )
            checkpoint.setApplyCursor(
                ScopeSyncCursorPayload(
                    createdAt: envelope.createdAtRaw,
                    eventId: envelope.eventId
                )
            )
        }
    }

    /// Layer 4 Defense: Rewinds durable `applyCursor` & `fetchCursor` back to the verified LKG
    /// checkpoint and reopens any inbox events strictly after that cursor so sequential replay
    /// can decrypt all messages cleanly after an LKG provider rollback.
    func rewindAfterLkgRestore(
        accountId: String,
        scopeCid: String,
        cursor: MlsLkgCursorSnapshot
    ) throws {
        guard let createdAtRaw = cursor.createdAt,
              !createdAtRaw.isEmpty,
              let eventId = cursor.eventId,
              !eventId.isEmpty else {
            return
        }
        let targetCursor = ScopeSyncCursorPayload(createdAt: createdAtRaw, eventId: eventId)
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let checkpoint = try E2eeSyncCheckpointDTO.loadOrCreate(
                accountId: accountId,
                scopeCid: scopeCid,
                context: context
            )
            checkpoint.setApplyCursor(targetCursor)
            checkpoint.setFetchCursor(targetCursor)

            let request = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            request.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND appliedAt != nil",
                accountId,
                scopeCid
            )
            for row in try context.fetch(request) {
                guard let envelope = try? JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: row.rawEnvelope) else {
                    continue
                }
                let isStrictlyAfter = envelope.createdAtRaw > createdAtRaw
                    || (envelope.createdAtRaw == createdAtRaw && envelope.eventId > eventId)
                if isStrictlyAfter {
                    row.appliedAt = nil
                    row.failureCategory = nil
                    row.applicationDisposition = nil
                }
            }
        }
    }

    func recordRepairIssue(
        accountId: String,
        scopeCid: String,
        eventId: String?,
        category: String,
        details: String?
    ) throws {
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            if let eventId,
               let event = try E2eeInboxEventDTO.load(
                   accountId: accountId,
                   scopeCid: scopeCid,
                   eventId: eventId,
                   context: context
               ) {
                event.failureCategory = category
            }
            E2eeRepairIssueDTO.create(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: eventId,
                category: category,
                details: details,
                context: context
            )
        }
    }

    /// Persists the only prerequisite that authorizes the partial-Welcome external-join path.
    /// Replaying the same Welcome is idempotent and retains the original evidence row.
    func recordNoMatchingKeyPackageJoinPrerequisite(
        accountId: String,
        scopeCid: String,
        eventId: String
    ) throws {
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let request = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
            request.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND eventId == %@ AND category == %@ AND resolvedAt == nil",
                accountId,
                scopeCid,
                eventId,
                Self.noMatchingKeyPackageJoinCategory
            )
            request.fetchLimit = 1
            guard try context.fetch(request).isEmpty else { return }
            E2eeRepairIssueDTO.create(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: eventId,
                category: Self.noMatchingKeyPackageJoinCategory,
                details: nil,
                context: context
            )
        }
    }

    func hasNoMatchingKeyPackageJoinPrerequisite(
        accountId: String,
        scopeCid: String
    ) throws -> Bool {
        try readAndWait { context in
            let request = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
            request.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND category == %@ AND resolvedAt == nil",
                accountId,
                scopeCid,
                Self.noMatchingKeyPackageJoinCategory
            )
            request.fetchLimit = 1
            return try context.count(for: request) > 0
        }
    }

    func clearNoMatchingKeyPackageJoinPrerequisite(
        accountId: String,
        scopeCid: String
    ) throws {
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let request = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
            request.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND category == %@ AND resolvedAt == nil",
                accountId,
                scopeCid,
                Self.noMatchingKeyPackageJoinCategory
            )
            let resolvedAt = Date().bridgeDate
            try context.fetch(request).forEach { $0.resolvedAt = resolvedAt }
        }
    }

    private func readAndWait<T>(_ body: (NSManagedObjectContext) throws -> T) throws -> T {
        var result: Result<T, Error>?
        let context = database.writableContext
        context.performAndWait {
            result = Result { try body(context) }
        }
        guard let result else {
            throw ClientError.Unexpected("Durable E2EE database read did not execute.")
        }
        return try result.get()
    }
}
