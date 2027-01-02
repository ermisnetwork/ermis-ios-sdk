//
// Copyright 2025 Ermis Inc.
//

import CoreData
import Foundation
import ErmisShared
import open_mls_ios

/// Makes a channel query call to the backend and updates the local storage with the results.
class ChannelUpdater: Worker {
    private let channelRepository: ChannelRepository
    private let callRepository: CallRepository
    private let e2eRepository: E2eRepository
    private let paginationStateHandler: MessagesPaginationStateHandling
    private let nonMlsAddLock = NSLock()
    private var nonMlsAddsInFlight: Set<String> = []

    init(
        channelRepository: ChannelRepository,
        callRepository: CallRepository,
        e2eRepository: E2eRepository,
        paginationStateHandler: MessagesPaginationStateHandling,
        database: DatabaseContainer,
        apiClient: APIClient
    ) {
        self.channelRepository = channelRepository
        self.callRepository = callRepository
        self.e2eRepository = e2eRepository
        self.paginationStateHandler = paginationStateHandler
        super.init(database: database, apiClient: apiClient)
    }

    var paginationState: MessagesPaginationState {
        paginationStateHandler.state
    }

    private func verifiedRemovalRoster(
        cid: ChannelId,
        targets: Set<UserId>,
        completion: @escaping (Result<(ghosts: [String], allTargetsNonActive: Bool, allTargetsAbsent: Bool), Error>) -> Void
    ) {
        let query = ChannelQuery(cid: cid, pageSize: 0, membersLimit: 100)
        apiClient.request(endpoint: .updateChannel(query: query)) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let payload):
                guard let members = payload.channel.members,
                      payload.channel.memberCount <= 100,
                      members.count >= payload.channel.memberCount else {
                    completion(.failure(ClientError.Unexpected("Incomplete channel membership roster")))
                    return
                }
                let presentTargets = targets.filter { uid in
                    members.contains(where: { $0.userId == uid })
                }
                let allTargetsAbsent = !targets.isEmpty && presentTargets.isEmpty
                let allTargetsNonActive = !targets.isEmpty && targets.allSatisfy { uid in
                    guard let member = members.first(where: { $0.userId == uid }) else { return false }
                    if member.isBanned == true { return true }
                    guard let role = member.role else { return false }
                    return role == .pending || role == .rejected || role == .skipped
                }
                let active = Set(members.filter { member in
                    guard let role = member.role else { return true }
                    return role != .rejected && role != .skipped
                }.map(\.userId))
                let queued = self.e2eRepository.getPendingRemoveMemberUserIds(channelCid: cid.rawValue)
                let ghosts = Set(queued).subtracting(active).sorted()
                completion(.success((ghosts: ghosts, allTargetsNonActive: allTargetsNonActive, allTargetsAbsent: allTargetsAbsent)))
            }
        }
    }

    /// Makes a channel query call to the backend and updates the local storage with the results.
    ///
    /// - Parameters:
    ///   - channelQuery: The channel query used in the request
    ///   - isInRecoveryMode: Determines whether the SDK is in offline recovery mode
    ///   - onChannelCreated: For some type of channels we need to obtain id from backend.
    ///     This callback is called with the obtained `cid` before the channel payload is saved to the DB.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    ///
    /// **Note**: If query messages pagination parameter is `nil` AKA updater is asked to fetch the first page of messages,
    /// the local channel's message history will be cleared before the channel payload is saved to the local storage.
    ///
    func update(
        channelQuery: ChannelQuery,
        isInRecoveryMode: Bool,
        onChannelCreated: ((ChannelId) -> Void)? = nil,
        completion: ((Result<ChannelPayload, Error>) -> Void)? = nil
    ) {
        if let pagination = channelQuery.pagination {
            paginationStateHandler.begin(pagination: pagination)
        }
        
        let didLoadFirstPage = channelQuery.pagination?.parameter == nil
        let didJumpToMessage: Bool = channelQuery.pagination?.parameter?.isJumpingToMessage == true
        let isChannelCreate = onChannelCreated != nil

        let completion: (Result<ChannelPayload, Error>) -> Void = { [weak database] result in
            do {
                if let pagination = channelQuery.pagination {
                    self.paginationStateHandler.end(pagination: pagination, with: result.map(\.messages))
                }

                let payload = try result.get()

                onChannelCreated?(payload.channel.cid)

                database?.write { session in
                    var preserveDecryptedTimeline = false
                    if let channelDTO = session.channel(cid: payload.channel.cid) {
                        if didLoadFirstPage && !didJumpToMessage {
                            preserveDecryptedTimeline = (session as? NSManagedObjectContext)?
                                .shouldPreserveExistingDecryptedMessages(in: channelDTO, for: payload.messages) ?? false
                            if !preserveDecryptedTimeline {
                                channelDTO.cleanAllMessagesExcludingLocalOnly()
                            }
                        } else if didJumpToMessage || didLoadFirstPage {
                            channelDTO.cleanAllMessagesExcludingLocalOnly()
                        }
                    }

                    let updatedChannel = try session.saveChannel(payload: payload,
                                                                 query: nil,
                                                                 cache: nil,
                                                                 shouldSavePinnedMessage: true)
                    if preserveDecryptedTimeline {
                        let preservedOldest = updatedChannel.messages
                            .filter { !$0.isLocalOnly && $0.decryptedMessage != nil && !$0.isHardDeleted && $0.deletedAt == nil }
                            .map { $0.createdAt.bridgeDate }
                            .min()
                        let candidates = [
                            updatedChannel.oldestMessageAt?.bridgeDate,
                            preservedOldest,
                            self.paginationState.oldestMessageAt
                        ].compactMap { $0 }
                        updatedChannel.oldestMessageAt = candidates.min()?.bridgeDate
                    } else {
                        updatedChannel.oldestMessageAt = self.paginationState.oldestMessageAt?.bridgeDate
                    }
                    updatedChannel.newestMessageAt = self.paginationState.newestMessageAt?.bridgeDate

                } completion: { error in
                    if let error = error {
                        completion?(.failure(error))
                        return
                    }
                    // Preview plaintext is process-local and is intentionally cleared on app
                    // relaunch. Rehydrate the visible page after its durable message/decrypt
                    // records have been merged; a scope sync with no new events has nothing to
                    // dispatch and cannot restore these previews on its own.
                    self.e2eRepository.hydrateCachedAttachmentPreviews(
                        messageIds: payload.messages.map(\.id),
                        cid: payload.channel.cid
                    )
                    self.e2eRepository.requestHistoryPage(
                        messages: payload.messages,
                        cid: payload.channel.cid,
                        showHistoryProgress: didLoadFirstPage && !isInRecoveryMode
                    )
                    completion?(.success(payload))
                }
            } catch {
                completion?(.failure(error))
            }
        }

        // B02-IOS-04: Non-gated inherited topics (`parentCid != nil && gate == false`) inherit
        // parent encryption and MUST NOT run independent KP consumption or MLS group creation.
        let isTopic = channelQuery.parentCid != nil
        let isInheritedNonGatedTopic = isTopic && channelQuery.channelPayload?.gate == false
        if isChannelCreate, channelQuery.mlsEnabled == true, !isInheritedNonGatedTopic {
            let userIds = Array(channelQuery.channelPayload?.members ?? [])
            let currentUserId = e2eRepository.mlsClient.userId ?? ""
            let deviceScope = e2eRepository.mlsClient.currentDeviceId ?? ""
            let canonicalProjectId = KeyPackageIdempotency.validUuidOrNil(channelQuery.projectId) ?? channelQuery.projectId

            let resolvedCid: ChannelId? = if channelQuery.channelPayload?.type == .messaging {
                e2eRepository.hashChannelId(projectId: canonicalProjectId, userIds: userIds)
            } else {
                channelQuery.cid
            }
            guard let cid = resolvedCid else {
                completion(.failure(ClientError.Unexpected("CID nil when creating channel")))
                return
            }

            let bootstrapScope = MlsBootstrapOperationCoordinator.ScopeKey(
                userId: currentUserId,
                deviceId: deviceScope,
                projectId: canonicalProjectId,
                targetKey: "create:\(cid.rawValue)"
            )

            // Capture long-lived collaborators directly so deallocating transient `ChannelUpdater`
            // mid-request NEVER strands `opToken` (`B02-IOS-07`).
            let repo = self.e2eRepository
            let api = self.apiClient

            // B02-IOS-06: Fail closed on corrupt/unreadable persisted bootstrap evidence BEFORE any
            // KeyPackage consumption or destructive cleanup.
            if repo.mlsBootstrapCoordinator.isPersistenceUnhealthy {
                completion(.failure(ClientError.Unexpected("mls_bootstrap_persistence_corrupt")))
                return
            }

            // B02-IOS-02, B02-IOS-03 & B02-IOS-06: Inspect existing local MLS group inside
            // `performMlsMutation` BEFORE consuming KeyPackages for BOTH DM and Team/Topic!
            let hasDurableBootstrapEvidence = repo.mlsBootstrapCoordinator.hasStaged(scope: bootstrapScope)
                || repo.mlsBootstrapCoordinator.hasPreparationIntent(scope: bootstrapScope)
            if !hasDurableBootstrapEvidence {
                switch repo.inspectLocalGroupStateForBootstrap(cid: cid) {
                case .established:
                    let reopenQuery = ChannelQuery(
                        cid: cid,
                        parentCid: channelQuery.parentCid,
                        topicCid: channelQuery.topicCid,
                        pageSize: channelQuery.pagination?.pageSize,
                        paginationParameter: channelQuery.pagination?.parameter,
                        membersLimit: channelQuery.membersLimit,
                        watchersLimit: channelQuery.watchersLimit
                    )
                    api.request(endpoint: .updateChannel(query: reopenQuery)) { result in
                        switch result {
                        case .success(let payload):
                            guard payload.channel.cid == cid, payload.channel.mlsEnabled else {
                                completion(
                                    .failure(
                                        ClientError.Unexpected(
                                            "mls_established_reopen_incompatible_channel"
                                        )
                                    )
                                )
                                return
                            }
                            completion(.success(payload))
                        case .failure(let error):
                            completion(.failure(error))
                        }
                    }
                    return
                case .stagedEpoch0:
                    completion(.failure(ClientError.Unexpected("mls_orphaned_epoch0_candidate_without_evidence")))
                    return
                case .uncertainError(let loadError):
                    completion(.failure(loadError))
                    return
                case .absent:
                    break
                }
            }

            guard let opToken = repo.mlsBootstrapCoordinator.tryBegin(
                scope: bootstrapScope,
                cid: cid.rawValue
            ) else {
                completion(.failure(ClientError.Unexpected("MLS channel creation is already in flight.")))
                return
            }

            let isStillOwned: () -> Bool = {
                repo.mlsBootstrapCoordinator.isOwner(opToken)
                    && repo.mlsClient.userId == bootstrapScope.userId
                    && (repo.mlsClient.currentDeviceId ?? "") == bootstrapScope.deviceId
            }

            let makeCreateEndpoint: (ChannelQuery) -> Endpoint<ChannelPayload> = { q in
                if q.parentCid != nil {
                    return .createTopic(isUpdate: false, query: q)
                }
                return .createChannel(query: q)
            }

            api.fetchServerCapabilities { capabilities in
                guard isStillOwned() else {
                    repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                    completion(.failure(ClientError.Unexpected("mls_bootstrap_ownership_lost")))
                    return
                }

                let supportsInviteJoinMode = capabilities.features.e2eeInviteJoinMode
                let channelType: ChannelType = isTopic
                    ? .topic
                    : (channelQuery.channelPayload?.type ?? cid.type)
                let wireInviteJoinMode = E2eeInviteJoinModePolicy.createRequestInviteJoinMode(
                    requestedMode: channelQuery.channelPayload?.e2eeInviteJoinMode,
                    channelType: channelType,
                    mlsEnabled: true,
                    isTopic: isTopic,
                    gate: isTopic ? true : channelQuery.channelPayload?.gate,
                    serverCapabilityEnabled: supportsInviteJoinMode
                )
                let effectiveInviteJoinMode = wireInviteJoinMode ?? .welcome

                var effectiveQuery = channelQuery
                effectiveQuery.channelPayload?.e2eeInviteJoinMode = wireInviteJoinMode

                let incomingIntentFingerprint = MlsBootstrapOperationCoordinator.createIntentFingerprint(
                    query: effectiveQuery,
                    cid: cid,
                    canonicalProjectId: canonicalProjectId
                )

                // B02-IOS-06 & B02-IOS-09: Perform serialized exact-candidate installation BEFORE
                // retiring coordinator/UUID; on install/mismatch error, durably retain
                // `acceptedAwaitingLocalInstall` so retry installs locally with 0 HTTP and replacement
                // candidates are NEVER merged!
                let installAcceptedCreate: (
                    MlsBootstrapOperationCoordinator.StagedBootstrap,
                    Int,
                    Bool,
                    ChannelPayload?,
                    Error?
                ) -> Void = { staged, acceptedEpoch, needsCatchupSync, channelPayload, conflictError in
                    guard isStillOwned() else {
                        repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                        completion(.failure(ClientError.Unexpected("mls_bootstrap_ownership_lost")))
                        return
                    }
                    if needsCatchupSync {
                        repo.beginBootstrapCatchup(cid: cid, targetEpoch: UInt64(max(1, acceptedEpoch)))
                    }
                    do {
                        _ = try repo.installAcceptedBootstrapCommit(
                            cid: cid,
                            expectedGroupId: staged.expectedGroupId,
                            expectedRatchetTree: staged.expectedRatchetTree,
                            expectedGroupInfo: staged.expectedGroupInfo,
                            acceptedEpoch: acceptedEpoch,
                            expectedUserId: bootstrapScope.userId,
                            expectedDeviceId: bootstrapScope.deviceId,
                            verifyOwnership: isStillOwned
                        )
                    } catch {
                        _ = repo.mlsBootstrapCoordinator.markAcceptedAwaitingLocalInstall(
                            opToken,
                            acceptedEpoch: acceptedEpoch,
                            needsCatchupSync: needsCatchupSync
                        )
                        completion(.failure(error))
                        return
                    }
                    guard repo.mlsBootstrapCoordinator.complete(opToken) else {
                        completion(.failure(ClientError.Unexpected("mls_bootstrap_ownership_lost")))
                        return
                    }
                    if !staged.kpScopeKey.isEmpty {
                        repo.keyPackageIdempotency.retireKey(
                            scopeKey: staged.kpScopeKey,
                            expectedKey: staged.idempotencyKey
                        )
                    }
                    let finishDelivery: () -> Void = {
                        if let conflictError {
                            completion(.failure(conflictError))
                        } else if let channelPayload {
                            completion(.success(channelPayload))
                        } else {
                            let fetchQuery = ChannelQuery(cid: cid)
                            api.request(endpoint: .updateChannel(query: fetchQuery)) { fetchRes in
                                switch fetchRes {
                                case .success(let payload):
                                    completion(.success(payload))
                                case .failure(let err):
                                    completion(.failure(err))
                                }
                            }
                        }
                    }
                    if needsCatchupSync {
                        // #12-audit (ChannelUpdater site 1/6): Create landed at advanced epoch;
                        // must not skip catch-up sync before releasing bootstrap readiness gate.
                        _ = repo.schedulePostExternalJoinSync(
                            cid: cid,
                            isForeground: true,
                            isBulkBackgroundJoin: false
                        ) {
                            repo.finishBootstrapCatchup(cid: cid, targetEpoch: UInt64(max(1, acceptedEpoch)))
                            finishDelivery()
                        }
                    } else {
                        finishDelivery()
                    }
                }

                let reconcileCreateOutcome: (
                    MlsBootstrapOperationCoordinator.StagedBootstrap,
                    ChannelPayload?,
                    Error?
                ) -> Void = { staged, channelPayload, failureError in
                    repo.fetchAuthoritativeGroupInfo(cid: cid) { giResult in
                        guard isStillOwned() else {
                            repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                            completion(.failure(ClientError.Unexpected("mls_bootstrap_ownership_lost")))
                            return
                        }
                        switch giResult {
                        case .success(let info):
                            let outcome = MlsBootstrapOperationCoordinator.verifyAuthoritativeGroupInfo(
                                serverGroupInfo: Data(info.groupInfo),
                                serverGroupId: info.groupId.map { Data($0) },
                                serverEpoch: info.epoch,
                                serverGroupGeneration: info.groupGeneration,
                                isStale: info.isStale,
                                expectedGroupInfo: staged.expectedGroupInfo
                            )
                            switch outcome {
                            case .acceptedEpoch1:
                                installAcceptedCreate(staged, max(1, info.epoch), false, channelPayload ?? info.channel, nil)
                            case .acceptedAdvancedEpoch:
                                installAcceptedCreate(staged, max(1, info.epoch), true, channelPayload ?? info.channel, nil)
                            case .provenCompetingWinner:
                                // B02-IOS-02: Remove exact staged candidate WHILE opToken is still owned!
                                repo.removeStagedCandidateIfMatches(
                                    cid: cid,
                                    expectedGroupId: staged.expectedGroupId,
                                    expectedRatchetTree: staged.expectedRatchetTree,
                                    expectedUserId: bootstrapScope.userId,
                                    expectedDeviceId: bootstrapScope.deviceId,
                                    verifyOwnership: isStillOwned
                                )
                                guard repo.mlsBootstrapCoordinator.complete(opToken) else {
                                    completion(.failure(ClientError.Unexpected("mls_bootstrap_ownership_lost")))
                                    return
                                }
                                if !staged.kpScopeKey.isEmpty {
                                    repo.keyPackageIdempotency.retireKey(
                                        scopeKey: staged.kpScopeKey,
                                        expectedKey: staged.idempotencyKey
                                    )
                                }
                                // #12-audit (ChannelUpdater site 2/6): Competing creator won;
                                // local staged group removed so catch-up sync is mandatory.
                                _ = repo.schedulePostExternalJoinSync(
                                    cid: cid,
                                    isForeground: repo.isForegroundScope(cid.rawValue),
                                    isBulkBackgroundJoin: false
                                )
                                completion(.success(channelPayload ?? info.channel))
                            case .pending:
                                _ = repo.mlsBootstrapCoordinator.handleTransmissionFailure(
                                    opToken,
                                    isDefinitePreCommit4xx: false
                                )
                                completion(.failure(failureError ?? ClientError.Unexpected("mls_bootstrap_outcome_pending")))
                            }
                        case .failure:
                            _ = repo.mlsBootstrapCoordinator.handleTransmissionFailure(
                                opToken,
                                isDefinitePreCommit4xx: false
                            )
                            completion(.failure(failureError ?? ClientError.Unexpected("mls_bootstrap_outcome_pending")))
                        }
                    }
                }

                let stageAndTransmitCreate: (String, String, [KeyPackage], [String]?, ChannelQuery) -> Void = {
                    kpScopeKey, idempotencyKey, keyPackages, welcomeTargetUserIds, baseQuery in
                    do {
                        let prepared = try repo.prepareBootstrapMlsBundle(
                            for: cid,
                            memberKeypackages: keyPackages,
                            expectedUserId: bootstrapScope.userId,
                            expectedDeviceId: bootstrapScope.deviceId,
                            verifyOwnership: isStillOwned
                        )

                        var updatedQuery = baseQuery
                        updatedQuery.channelPayload?.cid = cid
                        // #6: Omit redundant bootstrap `commit` on create channel & gated topic bootstrap;
                        // creator retains & merges its local OpenMLS pending commit via `installAcceptedBootstrapCommit`.
                        updatedQuery.channelPayload?.commit = nil
                        updatedQuery.channelPayload?.welcome = prepared.commitBundle.welcome.flatMap {
                            $0.isEmpty ? nil : $0.uint8Array
                        }
                        updatedQuery.channelPayload?.epoch = prepared.epoch
                        updatedQuery.channelPayload?.ratchetTree = prepared.ratchetTreeBytes.uint8Array
                        updatedQuery.channelPayload?.groupInfo = prepared.groupInfo.uint8Array
                        updatedQuery.channelPayload?.mlsEnabled = baseQuery.mlsEnabled
                        updatedQuery.channelPayload?.e2eeInviteJoinMode = wireInviteJoinMode
                        if isTopic {
                            // B02-IOS-04 & #11-P0: Independent MLS topics MUST send `gate: true`.
                            updatedQuery.channelPayload?.gate = true
                        }
                        if let welcomeBytes = updatedQuery.channelPayload?.welcome, !welcomeBytes.isEmpty {
                            updatedQuery.channelPayload?.welcomeTargetUserIds = welcomeTargetUserIds
                        } else {
                            updatedQuery.channelPayload?.welcomeTargetUserIds = nil
                        }

                        // Test seam (`B02-IOS-06`) to simulate interruption right after native save
                        // and before durable staged-record persistence.
                        if let hook = repo.onAfterBootstrapPrepareBeforeStagedPersist {
                            try hook(cid)
                        }

                        let staged = try repo.mlsBootstrapCoordinator.recordStagedTransmissionOrThrow(
                            token: opToken,
                            cid: cid.rawValue,
                            kpScopeKey: kpScopeKey,
                            idempotencyKey: idempotencyKey,
                            intentFingerprint: incomingIntentFingerprint,
                            payload: updatedQuery,
                            expectedGroupInfo: prepared.groupInfo,
                            expectedGroupId: prepared.groupId,
                            expectedRatchetTree: prepared.ratchetTreeBytes
                        )

                        api.request(endpoint: makeCreateEndpoint(updatedQuery)) { result in
                            guard isStillOwned() else {
                                repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                                completion(.failure(ClientError.Unexpected("mls_bootstrap_ownership_lost")))
                                return
                            }
                            switch result {
                            case .success(let payload):
                                if payload.channel.mlsEnabled {
                                    // B02-AND-10: Confirm authoritative GroupInfo BEFORE merging!
                                    reconcileCreateOutcome(staged, payload, nil)
                                } else {
                                    repo.removeStagedCandidateIfMatches(
                                        cid: cid,
                                        expectedGroupId: prepared.groupId,
                                        expectedRatchetTree: prepared.ratchetTreeBytes,
                                        expectedUserId: bootstrapScope.userId,
                                        expectedDeviceId: bootstrapScope.deviceId,
                                        verifyOwnership: isStillOwned
                                    )
                                    if repo.mlsBootstrapCoordinator.complete(opToken), !kpScopeKey.isEmpty {
                                        repo.keyPackageIdempotency.retireKey(
                                            scopeKey: kpScopeKey,
                                            expectedKey: idempotencyKey
                                        )
                                    }
                                    completion(.success(payload))
                                }
                            case .failure(let error):
                                let isDefinite = KeyPackageIdempotency.isDefinitePreCommitRejection(error)
                                if repo.mlsBootstrapCoordinator.canDeleteOnDefiniteFirstFailure(
                                    opToken,
                                    isDefinitePreCommit4xx: isDefinite
                                ) {
                                    repo.removeStagedCandidateIfMatches(
                                        cid: cid,
                                        expectedGroupId: prepared.groupId,
                                        expectedRatchetTree: prepared.ratchetTreeBytes,
                                        expectedUserId: bootstrapScope.userId,
                                        expectedDeviceId: bootstrapScope.deviceId,
                                        verifyOwnership: isStillOwned
                                    )
                                }
                                if repo.mlsBootstrapCoordinator.handleTransmissionFailure(
                                    opToken,
                                    isDefinitePreCommit4xx: isDefinite
                                ), !kpScopeKey.isEmpty {
                                    repo.keyPackageIdempotency.fenceReplayUnavailable(
                                        scopeKey: kpScopeKey,
                                        expectedKey: idempotencyKey
                                    )
                                }
                                completion(.failure(error))
                            }
                        }
                    } catch let error {
                        repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                        log.error("Failed to stage MLS channel bootstrap", subsystems: .mls)
                        completion(.failure(error))
                    }
                }

                // Staged retry path (persisted across runtime resets / restarts — `B02-IOS-06`, `B02-IOS-11`):
                if let staged = repo.mlsBootstrapCoordinator.getStaged(scope: bootstrapScope) {
                    let stagedFingerprint: String = {
                        if !staged.intentFingerprint.isEmpty { return staged.intentFingerprint }
                        if let q = staged.payload as? ChannelQuery {
                            return MlsBootstrapOperationCoordinator.createIntentFingerprint(
                                query: q,
                                cid: cid,
                                canonicalProjectId: canonicalProjectId
                            )
                        }
                        return ""
                    }()
                    if stagedFingerprint != incomingIntentFingerprint {
                        // B02-IOS-11: Different logical creation intent (e.g., changed roster/invites/gate/mode)
                        // MUST NEVER transmit the stale persisted ChannelQuery! Reconcile the existing
                        // operation read-only and surface an explicit conflict/pending error.
                        if staged.acceptedAwaitingLocalInstall {
                            installAcceptedCreate(
                                staged,
                                staged.acceptedEpoch ?? 1,
                                staged.needsCatchupSync,
                                nil,
                                ClientError.Unexpected("mls_create_intent_conflict_existing_channel_accepted")
                            )
                            return
                        }
                        repo.fetchAuthoritativeGroupInfo(cid: cid) { giResult in
                            guard isStillOwned() else {
                                repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                                completion(.failure(ClientError.Unexpected("mls_bootstrap_ownership_lost")))
                                return
                            }
                            switch giResult {
                            case .success(let info):
                                let outcome = MlsBootstrapOperationCoordinator.verifyAuthoritativeGroupInfo(
                                    serverGroupInfo: Data(info.groupInfo),
                                    serverGroupId: info.groupId.map { Data($0) },
                                    serverEpoch: info.epoch,
                                    serverGroupGeneration: info.groupGeneration,
                                    isStale: info.isStale,
                                    expectedGroupInfo: staged.expectedGroupInfo
                                )
                                switch outcome {
                                case .acceptedEpoch1:
                                    installAcceptedCreate(
                                        staged,
                                        max(1, info.epoch),
                                        false,
                                        nil,
                                        ClientError.Unexpected("mls_create_intent_conflict_existing_channel_accepted")
                                    )
                                case .acceptedAdvancedEpoch:
                                    installAcceptedCreate(
                                        staged,
                                        max(1, info.epoch),
                                        true,
                                        nil,
                                        ClientError.Unexpected("mls_create_intent_conflict_existing_channel_accepted")
                                    )
                                case .provenCompetingWinner:
                                    repo.removeStagedCandidateIfMatches(
                                        cid: cid,
                                        expectedGroupId: staged.expectedGroupId,
                                        expectedRatchetTree: staged.expectedRatchetTree,
                                        expectedUserId: bootstrapScope.userId,
                                        expectedDeviceId: bootstrapScope.deviceId,
                                        verifyOwnership: isStillOwned
                                    )
                                    _ = repo.mlsBootstrapCoordinator.complete(opToken)
                                    if !staged.kpScopeKey.isEmpty {
                                        repo.keyPackageIdempotency.retireKey(
                                            scopeKey: staged.kpScopeKey,
                                            expectedKey: staged.idempotencyKey
                                        )
                                    }
                                    // #12-audit (ChannelUpdater site 3/6): Staged create conflict superseded
                                    // by competing winner; catch-up sync via UnifiedSyncScheduler is mandatory.
                                    _ = repo.schedulePostExternalJoinSync(
                                        cid: cid,
                                        isForeground: repo.isForegroundScope(cid.rawValue),
                                        isBulkBackgroundJoin: false
                                    )
                                    completion(.failure(ClientError.Unexpected("mls_create_intent_conflict_superseded")))
                                case .pending:
                                    repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                                    completion(.failure(ClientError.Unexpected("mls_create_intent_conflict_pending")))
                                }
                            case .failure:
                                repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                                completion(.failure(ClientError.Unexpected("mls_create_intent_conflict_pending")))
                            }
                        }
                        return
                    }
                    if staged.acceptedAwaitingLocalInstall {
                        installAcceptedCreate(staged, staged.acceptedEpoch ?? 1, staged.needsCatchupSync, nil, nil)
                        return
                    }
                    if let stagedQuery = staged.payload as? ChannelQuery {
                        guard let updatedStaged = repo.mlsBootstrapCoordinator.recordStagedRetry(opToken) else {
                            repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                            completion(.failure(ClientError.Unexpected("mls_bootstrap_persistence_failed")))
                            return
                        }
                        api.request(endpoint: makeCreateEndpoint(stagedQuery)) { result in
                            guard isStillOwned() else {
                                repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                                completion(.failure(ClientError.Unexpected("mls_bootstrap_ownership_lost")))
                                return
                            }
                            switch result {
                            case .success(let payload):
                                if payload.channel.mlsEnabled {
                                    reconcileCreateOutcome(updatedStaged, payload, nil)
                                } else {
                                    repo.removeStagedCandidateIfMatches(
                                        cid: cid,
                                        expectedGroupId: updatedStaged.expectedGroupId,
                                        expectedRatchetTree: updatedStaged.expectedRatchetTree,
                                        expectedUserId: bootstrapScope.userId,
                                        expectedDeviceId: bootstrapScope.deviceId,
                                        verifyOwnership: isStillOwned
                                    )
                                    if repo.mlsBootstrapCoordinator.complete(opToken), !updatedStaged.kpScopeKey.isEmpty {
                                        repo.keyPackageIdempotency.retireKey(
                                            scopeKey: updatedStaged.kpScopeKey,
                                            expectedKey: updatedStaged.idempotencyKey
                                        )
                                    }
                                    completion(.success(payload))
                                }
                            case .failure(let error):
                                reconcileCreateOutcome(updatedStaged, nil, error)
                            }
                        }
                        return
                    }
                    // Staged record exists without reconstructable payload -> reconcile directly via GroupInfo!
                    reconcileCreateOutcome(staged, nil, nil)
                    return
                }

                // B02-IOS-06: Deterministic interrupted-preparation recovery (interrupted AFTER
                // KP consume / native save and BEFORE durable staged-record persistence) with ZERO
                // additional KeyPackage consumption!
                if let prepIntent = repo.mlsBootstrapCoordinator.getPreparationIntent(scope: bootstrapScope) {
                    switch repo.inspectLocalGroupStateForBootstrap(cid: cid) {
                    case .established:
                        repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                        completion(.failure(ClientError.Unexpected("mls_bootstrap_existing_established_group")))
                        return
                    case .uncertainError(let err):
                        repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                        completion(.failure(err))
                        return
                    case .stagedEpoch0(let gid, let tree, _):
                        let removed = repo.removeStagedCandidateIfMatches(
                            cid: cid,
                            expectedGroupId: prepIntent.expectedGroupId ?? gid,
                            expectedRatchetTree: prepIntent.expectedRatchetTree ?? tree,
                            expectedUserId: bootstrapScope.userId,
                            expectedDeviceId: bootstrapScope.deviceId,
                            verifyOwnership: isStillOwned
                        )
                        guard removed else {
                            repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                            completion(.failure(ClientError.Unexpected("mls_interrupted_candidate_cleanup_failed")))
                            return
                        }
                    case .absent:
                        break
                    }
                    if prepIntent.intentFingerprint != incomingIntentFingerprint {
                        try? repo.mlsBootstrapCoordinator.clearPreparationIntent(opToken)
                        repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                        completion(.failure(ClientError.Unexpected("mls_create_intent_conflict_interrupted_cleaned")))
                        return
                    }
                    do {
                        let recoveredKps = try prepIntent.consumedKeyPackageBytes.map {
                            try KeyPackage.fromBytes(data: Data($0))
                        }
                        stageAndTransmitCreate(
                            prepIntent.kpScopeKey,
                            prepIntent.idempotencyKey,
                            recoveredKps,
                            prepIntent.welcomeTargetUserIds,
                            effectiveQuery
                        )
                    } catch {
                        repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                        completion(.failure(error))
                    }
                    return
                }

                // B04 `.externalJoin` mode (creator multi-device fix `#21`):
                // Fetch ONLY `purpose: "own_devices"` KeyPackages for creator's sibling devices
                // (NEVER peer KeyPackages!). Build Welcome + `welcome_target_user_ids: [selfUserId]`
                // ONLY when >= 1 sibling device KP exists; otherwise solo bootstrap omitting `welcome`.
                if effectiveInviteJoinMode == .externalJoin {
                    let trimmedSelfId = currentUserId.trimmingCharacters(in: .whitespacesAndNewlines)
                    let peerExcluded = Set(userIds).subtracting(trimmedSelfId.isEmpty ? [] : [trimmedSelfId])
                    guard !trimmedSelfId.isEmpty else {
                        do {
                            try repo.mlsBootstrapCoordinator.beginPreparationIntent(
                                token: opToken,
                                cid: cid.rawValue,
                                kpScopeKey: "",
                                idempotencyKey: KeyPackageIdempotency.generateUuidV7(),
                                intentFingerprint: incomingIntentFingerprint,
                                consumedKeyPackageBytes: [],
                                welcomeTargetUserIds: nil,
                                createQuery: effectiveQuery
                            )
                            stageAndTransmitCreate("", "", [], nil, effectiveQuery)
                        } catch let error {
                            repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                            completion(.failure(error))
                        }
                        return
                    }

                    repo.consumeKeyPackagesBatchTracked(
                        targetUserIds: [trimmedSelfId],
                        purpose: .ownDevices,
                        cid: cid.rawValue,
                        parentCid: effectiveQuery.parentCid?.rawValue,
                        projectId: canonicalProjectId,
                        excludedUserIds: peerExcluded,
                        completion: { [cid] result in
                            switch result {
                            case .success(let tracked):
                                guard isStillOwned() else {
                                    repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                                    completion(.failure(ClientError.Unexpected("mls_bootstrap_ownership_lost")))
                                    return
                                }
                                let ownWelcomeTargets: [String]? = tracked.keyPackages.isEmpty
                                    ? nil
                                    : [trimmedSelfId]
                                do {
                                    let kpBytes = try tracked.keyPackages.map { Array(try $0.toBytes()) }
                                    try repo.mlsBootstrapCoordinator.beginPreparationIntent(
                                        token: opToken,
                                        cid: cid.rawValue,
                                        kpScopeKey: tracked.kpScopeKey ?? "",
                                        idempotencyKey: tracked.idempotencyKey,
                                        intentFingerprint: incomingIntentFingerprint,
                                        consumedKeyPackageBytes: kpBytes,
                                        welcomeTargetUserIds: ownWelcomeTargets,
                                        createQuery: effectiveQuery
                                    )
                                    stageAndTransmitCreate(
                                        tracked.kpScopeKey ?? "",
                                        tracked.idempotencyKey,
                                        tracked.keyPackages,
                                        ownWelcomeTargets,
                                        effectiveQuery
                                    )
                                } catch let error {
                                    repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                                    log.error("Failed to persist external_join bootstrap preparation intent", subsystems: .mls)
                                    completion(.failure(error))
                                }
                            case .failure(let error):
                                repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                                log.error("Consume own_devices keypackages failed: \(error)", subsystems: .mls)
                                completion(.failure(error))
                            }
                        }
                    )
                    return
                }

                // `.welcome` mode (DM default, explicit `.welcome`, or legacy server lacking capability):
                // #11-P0: Exclude ineligible parent members (`Pending`/`Rejected`/`Skipped`/`Banned`/`Blocked`)
                // from gated topic KeyPackage fetches, ratchet tree construction, and `welcome_target_user_ids`
                // while keeping Group Admin Muted (`restricted_until`) active members eligible (decision M2).
                var gatedTopicExcludedUserIds: Set<String> = []
                let kpTargetUserIds: [String]
                if isTopic, let parentCid = effectiveQuery.parentCid {
                    var parentInputs: [KeyPackageIdempotency.MemberBootstrapEligibilityInput] = []
                    var parentRosterComplete = false
                    self.database.viewContext.performAndWait {
                        guard let parentDTO = ChannelDTO.load(cid: parentCid, context: self.database.viewContext) else {
                            return
                        }
                        parentInputs = parentDTO.members.map { member in
                            KeyPackageIdempotency.MemberBootstrapEligibilityInput(
                                userId: member.user.userId,
                                role: member.channelRoleRaw.map(MemberRole.init(rawValue:)),
                                isBanned: member.isBanned,
                                isBlocked: member.isBlocked
                            )
                        }
                        let loadedJoinedCount = parentDTO.members.filter(\.isJoined).count
                        parentRosterComplete = parentDTO.memberCount > 0 && loadedJoinedCount >= parentDTO.memberCount
                    }
                    let filtered = KeyPackageIdempotency.filterGatedTopicBootstrapTargets(
                        requestedUserIds: userIds,
                        currentUserId: currentUserId,
                        parentMembers: parentInputs,
                        parentRosterComplete: parentRosterComplete
                    )
                    kpTargetUserIds = filtered.eligibleTargets
                    gatedTopicExcludedUserIds = filtered.excludedUserIds
                } else {
                    kpTargetUserIds = userIds
                }

                let hasPeer = kpTargetUserIds.contains { !$0.isEmpty && $0 != currentUserId }
                let purpose: KeyPackageConsumePurpose = {
                    if !hasPeer { return .ownDevices }
                    if isTopic { return .createGatedTopic }
                    if effectiveQuery.channelPayload?.type == .messaging { return .createDm }
                    return .createTeam
                }()

                repo.consumeKeyPackagesBatchTracked(
                    targetUserIds: kpTargetUserIds,
                    purpose: purpose,
                    cid: cid.rawValue,
                    parentCid: effectiveQuery.parentCid?.rawValue,
                    projectId: canonicalProjectId,
                    excludedUserIds: gatedTopicExcludedUserIds,
                    completion: { [cid] result in
                        switch result {
                        case .success(let tracked):
                            guard isStillOwned() else {
                                repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                                completion(.failure(ClientError.Unexpected("mls_bootstrap_ownership_lost")))
                                return
                            }
                            // B02-IOS-04: Older Bellboy servers (without B04 capability) rejected gated
                            // E2EE topics without a non-empty `welcome`. Defer explicitly without
                            // staging an orphaned epoch-0 candidate when 0 recipient KPs are returned.
                            if isTopic && tracked.keyPackages.isEmpty && !supportsInviteJoinMode {
                                if let scopeKey = tracked.kpScopeKey {
                                    repo.keyPackageIdempotency.retireKey(
                                        scopeKey: scopeKey,
                                        expectedKey: tracked.idempotencyKey
                                    )
                                }
                                repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                                completion(.failure(ClientError.Unexpected("mls_gated_topic_requires_recipient_key_packages")))
                                return
                            }
                            let gatedWelcomeTargets: [String]? = isTopic
                                ? KeyPackageIdempotency.resolveEnableWelcomeTargetUserIds(
                                    coveredUserIds: tracked.coveredUserIds.subtracting(gatedTopicExcludedUserIds),
                                    hasNonEmptyWelcome: !tracked.keyPackages.isEmpty
                                )
                                : nil
                            do {
                                let kpBytes = try tracked.keyPackages.map { Array(try $0.toBytes()) }
                                try repo.mlsBootstrapCoordinator.beginPreparationIntent(
                                    token: opToken,
                                    cid: cid.rawValue,
                                    kpScopeKey: tracked.kpScopeKey ?? "",
                                    idempotencyKey: tracked.idempotencyKey,
                                    intentFingerprint: incomingIntentFingerprint,
                                    consumedKeyPackageBytes: kpBytes,
                                    welcomeTargetUserIds: gatedWelcomeTargets,
                                    createQuery: effectiveQuery
                                )
                                stageAndTransmitCreate(
                                    tracked.kpScopeKey ?? "",
                                    tracked.idempotencyKey,
                                    tracked.keyPackages,
                                    gatedWelcomeTargets,
                                    effectiveQuery
                                )
                            } catch let error {
                                repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                                log.error("Failed to persist bootstrap preparation intent", subsystems: .mls)
                                completion(.failure(error))
                            }
                        case .failure(let error):
                            repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                            log.error("Consume channel's keypackage failed: \(error)", subsystems: .mls)
                            completion(.failure(error))
                        }
                    }
                )
            }
            return
        } else {
            // B04 Wave 0 Spec Gate: NEVER send `e2ee_invite_join_mode` on plaintext channels or non-gated topics.
            var sanitizedQuery = channelQuery
            sanitizedQuery.channelPayload?.e2eeInviteJoinMode = nil
            let sanitizedEndpoint: Endpoint<ChannelPayload> = {
                if sanitizedQuery.parentCid != nil {
                    return .createTopic(isUpdate: !isChannelCreate, query: sanitizedQuery)
                } else {
                    return isChannelCreate ? .createChannel(query: sanitizedQuery) :
                        .updateChannel(query: sanitizedQuery)
                }
            }()
            if isInRecoveryMode {
                apiClient.recoveryRequest(endpoint: sanitizedEndpoint, completion: completion)
            } else {
                apiClient.request(endpoint: sanitizedEndpoint, completion: completion)
            }
        }
    }

    /// Updates specific channel with new data.
    /// - Parameters:
    ///   - channelPayload: New channel data.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func updateChannel(channelPayload: ChannelEditDetailPayload, completion: ((Error?) -> Void)? = nil) {
        let sendUpdate: (ChannelEditDetailPayload) -> Void = { [weak self] payloadToSend in
            self?.apiClient.request(endpoint: .updateChannel(channelPayload: payloadToSend)) { [weak self] result in
                switch result {
                case let .success(payload):
                    self?.database.write { (session) in
                        try session.saveChannel(payload: payload.channel, query: nil, cache: nil)
                    } completion: { _ in
                        completion?(nil)
                    }
                case let .failure(error):
                    completion?(error)
                }
            }
        }

        guard channelPayload.e2eeInviteJoinMode != nil else {
            sendUpdate(channelPayload)
            return
        }

        // B04 guard: validate plaintext / non-gated topic / server capability before sending `e2ee_invite_join_mode`.
        var localMlsEnabled: Bool?
        var localGate: Bool?
        if let cid = channelPayload.cid {
            database.viewContext.performAndWait {
                if let dto = ChannelDTO.load(cid: cid, context: self.database.viewContext) {
                    localMlsEnabled = dto.mlsEnabled
                    localGate = dto.gate?.boolValue ?? false
                }
            }
        }
        if localMlsEnabled == false {
            completion?(ClientError.Unexpected("e2ee_invite_join_mode requires mls_enabled=true"))
            return
        }
        if channelPayload.cid?.type == .topic, localGate == false {
            completion?(ClientError.Unexpected("e2ee_invite_join_mode cannot be updated on non-gated topics"))
            return
        }

        apiClient.fetchServerCapabilities { capabilities in
            guard capabilities.features.e2eeInviteJoinMode else {
                completion?(ClientError.Unexpected("Server does not support e2ee_invite_join_mode"))
                return
            }
            sendUpdate(channelPayload)
        }
    }

    /// Deletes the specific channel.
    /// - Parameters:
    ///   - cid: The channel identifier.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func deleteChannel(cid: ChannelId, completion: ((Error?) -> Void)? = nil) {
        apiClient.request(endpoint: .deleteChannel(cid: cid)) { [weak self] result in
            switch result {
            case .success:
                self?.database.write {
                    if let channel = $0.channel(cid: cid) {
                        channel.truncatedAt = channel.lastMessageAt ?? channel.createdAt
                        channel.deletedAt = channel.updatedAt
                    }
                } completion: { error in
                    completion?(error)
                }
            case let .failure(error):
                log.error("Delete Channel on request fail \(error)")
                // Note: not removing local channel if not removed on backend
                completion?(result.error)
            }
        }
    }

    /// Deletes all messages of the specific channel.
    /// - Parameters:
    ///   - cid: The channel identifier.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func deleteChannelMessages(cid: ChannelId, forMe: Bool, completion: ((Error?) -> Void)? = nil) {
        apiClient.request(endpoint: .truncatedChannel(cid: cid, forMe: forMe)) { [weak self] result in
            switch result {
            case .success:
                self?.database.write {
                    if let channel = $0.channel(cid: cid) {
                        channel.truncatedAt = channel.lastMessageAt ?? channel.createdAt
                    }
                } completion: { error in
                    completion?(error)
                }
            case let .failure(error):
                log.error("Truncated channel on request fail \(error)")
                // Note: not removing local channel if not removed on backend
                completion?(result.error)
            }
        }
    }

    /// Creates a new message in the local DB and sets its local state to `.pendingSend`.
    ///
    /// - Parameters:
    ///   - cid: The cid of the channel the message is create in.
    ///   - messageId: The id for the sent message.
    ///   - text: Text of the message.
    ///   - pinning: Pins the new message. Nil if should not be pinned.
    ///   - isSilent: A flag indicating whether the message is a silent message. Silent messages are special messages that don't increase the unread messages count nor mark a channel as unread.
    ///   - attachments: An array of the attachments for the message.
    ///   - stickerUrl: The url of sticker.
    ///   - quotedMessageId: An id of the message new message quotes. (inline reply)
    ///   - completion: Called when saving the message to the local DB finishes.
    ///
    func createNewMessage(
        in cid: ChannelId,
        messageId: MessageId?,
        text: String,
        isSilent: Bool,
        command: String?,
        arguments: String?,
        attachments: [AnyAttachmentPayload] = [],
        stickerUrl: URL? = nil,
        mentionedUserIds: [UserId],
        mentionedAll: Bool,
        quotedMessageId: MessageId?,
        completion: ((Result<ChatMessage, Error>) -> Void)? = nil
    ) {
        var newMessage: ChatMessage?
        database.write({ (session) in
            let newMessageDTO = try session.createNewMessage(
                in: cid,
                messageId: messageId,
                text: text,
                command: command,
                arguments: arguments,
                parentMessageId: nil,
                attachments: attachments,
                stickerUrl: stickerUrl,
                mentionedUserIds: mentionedUserIds,
                mentionedAll: mentionedAll,
                isSilent: isSilent,
                quotedMessageId: quotedMessageId,
                createdAt: nil
            )

            newMessageDTO.localMessageState = .pendingSend
            newMessage = try newMessageDTO.asModel()
        }) { error in
            if let message = newMessage, error == nil {
                completion?(.success(message))
            } else {
                completion?(.failure(error ?? ClientError.Unknown()))
            }
        }
    }

    /// Add users to the channel as members.
    /// - Parameters:
    ///   - currentUserId: the id of the current user.
    ///   - cid: The Id of the channel where you want to add the users.
    ///   - userIds: User ids to add to the channel.
    ///   - isMlsEnabled: True if the channel with cid has mls enable.
    ///   - noPending: True when an admin adds active members directly without pending invitation (`B04`).
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func addMembers(
        currentUserId: UserId? = nil,
        cid: ChannelId,
        isMlsEnabled: Bool,
        userIds: Set<UserId>,
        noPending: Bool = false,
        completion: ((Error?) -> Void)? = nil
    ) {
        if isMlsEnabled {
            do {
                if try e2eRepository.resumeMembershipMutation(cid: cid, action: "add", targets: userIds,
                    completion: { completion?($0) }) { return }
            } catch { completion?(error); return }
            guard e2eRepository.tryBeginMembershipPreparation(cid: cid) else {
                completion?(ClientError.Unexpected("Membership operation is already in flight"))
                return
            }
            let finishPreparation: (Error?) -> Void = { [weak e2eRepository] error in
                e2eRepository?.endMembershipPreparation(cid: cid)
                completion?(error)
            }
            let sendMembershipOnlyAdd: (String?, String?, @escaping (Error?) -> Void) -> Void = {
                [weak self] kpScopeKey, kpIdempotencyKey, done in
                guard let self else {
                    done(ClientError.Unexpected("ChannelUpdater deallocated"))
                    return
                }
                self.e2eRepository.clearMembershipMutationIntent(cid: cid)
                let repo = self.e2eRepository
                self.apiClient.request(
                    endpoint: .addMembers(
                        cid: cid,
                        userIds: userIds,
                        mlsBody: nil,
                        noPending: noPending
                    )
                ) { result in
                    if let apiError = (result.error as? ErmisApiError)
                        ?? ((result.error as? ClientError)?.underlyingError as? ErmisApiError),
                       apiError.type == .alreadyIsMember
                        || apiError.message.contains("member_already_exists_or_invited") {
                        if let kpScope = kpScopeKey, let kpKey = kpIdempotencyKey {
                            repo.keyPackageIdempotency.retireKey(
                                scopeKey: kpScope,
                                expectedKey: kpKey
                            )
                        }
                        let attributedPending = userIds.count == 1 ? userIds.sorted() : []
                        done(
                            ClientError.AddMembersAlreadyInvitedOrExisting(
                                pendingUserIds: attributedPending,
                                activeMemberUserIds: [],
                                underlyingError: apiError
                            )
                        )
                        return
                    }
                    if result.error == nil, let kpScope = kpScopeKey, let kpKey = kpIdempotencyKey {
                        // B02-IOS-05: Retire exact key on completed 0-KP membership-only add!
                        repo.keyPackageIdempotency.retireKey(
                            scopeKey: kpScope,
                            expectedKey: kpKey
                        )
                    }
                    done(result.error)
                }
            }

            apiClient.fetchServerCapabilities { [weak self] capabilities in
                guard let self else {
                    finishPreparation(ClientError.Unexpected("ChannelUpdater deallocated"))
                    return
                }
                var localCachedMode: E2eeInviteJoinMode?
                self.database.viewContext.performAndWait {
                    localCachedMode = ChannelDTO.load(cid: cid, context: self.database.viewContext)?.e2eeInviteJoinMode
                }
                let supportsInviteJoinMode = capabilities.features.e2eeInviteJoinMode

                let preflightQuery = ChannelQuery(cid: cid, pageSize: 0, membersLimit: 100)
                self.apiClient.request(endpoint: .updateChannel(query: preflightQuery)) { [weak self] queryResult in
                    guard let self else {
                        finishPreparation(ClientError.Unexpected("ChannelUpdater deallocated"))
                        return
                    }
                    switch queryResult {
                    case .failure(let error):
                        // If server supports `external_join` and local channel is known to be in
                        // `.externalJoin` mode (and `!noPending`), avoid stalling on roster fetch;
                        // otherwise fail closed before consuming KPs (preserves B02/B03 behavior).
                        let fallbackMode = E2eeInviteJoinModePolicy.effectiveMode(
                            explicitMode: localCachedMode,
                            channelType: cid.type
                        )
                        if supportsInviteJoinMode, !noPending, fallbackMode == .externalJoin {
                            sendMembershipOnlyAdd(nil, nil, finishPreparation)
                            return
                        }
                        finishPreparation(error)
                        return
                    case .success(let payload):
                        if let serverMode = payload.channel.e2eeInviteJoinMode, payload.channel.mlsEnabled {
                            self.database.write { session in
                                if let dto = session.channel(cid: cid) {
                                    dto.e2eeInviteJoinMode = serverMode
                                }
                            }
                        }
                        let effectiveMode = E2eeInviteJoinModePolicy.effectiveMode(
                            explicitMode: payload.channel.e2eeInviteJoinMode ?? localCachedMode,
                            channelType: cid.type
                        )

                        // Check overlapping pending/active members whenever members were returned.
                        if let members = payload.channel.members {
                            let overlappingMembers = members.filter { member in
                                guard userIds.contains(member.userId) else { return false }
                                guard let role = member.role else { return true }
                                return role != .rejected && role != .skipped
                            }
                            if !overlappingMembers.isEmpty {
                                let pendingIds = overlappingMembers
                                    .filter { $0.role == .pending }
                                    .map(\.userId)
                                    .sorted()
                                let activeIds = overlappingMembers
                                    .filter { $0.role != .pending }
                                    .map(\.userId)
                                    .sorted()
                                self.database.write({ session in
                                    _ = try session.saveChannel(payload: payload.channel, query: nil, cache: nil)
                                }, completion: { _ in
                                    finishPreparation(
                                        ClientError.AddMembersAlreadyInvitedOrExisting(
                                            pendingUserIds: pendingIds,
                                            activeMemberUserIds: activeIds
                                        )
                                    )
                                })
                                return
                            }
                        }

                        // B04 `.externalJoin` mode (when `!noPending` and server capability is enabled):
                        // Skip peer KeyPackage fetch completely and omit ALL MLS fields so invitees
                        // are recorded as Pending only and External Join after accepting!
                        if supportsInviteJoinMode, !noPending, effectiveMode == .externalJoin {
                            sendMembershipOnlyAdd(nil, nil, finishPreparation)
                            return
                        }

                        // `.welcome` mode (or `noPending == true`, or legacy server without capability):
                        // Require complete ghost roster before building an MLS add commit.
                        guard let members = payload.channel.members,
                              payload.channel.memberCount <= 100,
                              members.count >= payload.channel.memberCount else {
                            finishPreparation(ClientError.Unexpected("Incomplete channel membership roster"))
                            return
                        }
                        let active = Set(members.filter { member in
                            guard let role = member.role else { return true }
                            return role != .rejected && role != .skipped
                        }.map(\.userId))
                        let queued = self.e2eRepository.getPendingRemoveMemberUserIds(channelCid: cid.rawValue)
                        let ghosts = Set(queued).union(userIds).subtracting(active).sorted()
                        log.info(
                            "[MLS] state=ghost_roster_verified member_count=\(members.count) queued_count=\(queued.count) inactive_count=\(ghosts.count)",
                            subsystems: .mls
                        )

                        self.e2eRepository.consumeKeyPackagesBatchTracked(
                            targetUserIds: Array(userIds),
                            purpose: .addMembers,
                            cid: cid.rawValue,
                            projectId: cid.projectId
                        ) { [weak self] packages in
                            guard let self else {
                                finishPreparation(ClientError.Unexpected("ChannelUpdater deallocated"))
                                return
                            }
                            do {
                                let tracked = try packages.get()
                                let resolvedPackages = tracked.keyPackages
                                if resolvedPackages.isEmpty {
                                    // Safe 0-KP fallback: send membership-only pending invite (omitting MLS fields)
                                    // so invitees can External Join upon accept without crashing the invite flow.
                                    sendMembershipOnlyAdd(tracked.kpScopeKey, tracked.idempotencyKey, finishPreparation)
                                    return
                                }
                                try self.e2eRepository.prepareMembershipAdd(
                                    cid: cid,
                                    targets: userIds,
                                    ghosts: ghosts,
                                    keyPackages: resolvedPackages,
                                    kpScopeKey: tracked.kpScopeKey,
                                    kpIdempotencyKey: tracked.idempotencyKey,
                                    noPending: noPending
                                )
                                try self.e2eRepository.resumeMembershipMutation(cid: cid, action: "add", targets: userIds,
                                    completion: finishPreparation)
                            } catch { finishPreparation(error) }
                        }
                    }
                }
            }
            return
        }

        nonMlsAddLock.lock()
        let inserted = nonMlsAddsInFlight.insert(cid.rawValue).inserted
        nonMlsAddLock.unlock()
        guard inserted else {
            completion?(ClientError.Unexpected("Membership operation is already in flight"))
            return
        }

        let finishNonMlsAdd: (Error?) -> Void = { [weak self] error in
            if let self {
                self.nonMlsAddLock.lock()
                self.nonMlsAddsInFlight.remove(cid.rawValue)
                self.nonMlsAddLock.unlock()
            }
            completion?(error)
        }

        let performNonMlsAdd: () -> Void = { [weak self] in
            guard let self else {
                finishNonMlsAdd(ClientError.Unexpected("ChannelUpdater deallocated"))
                return
            }
            self.apiClient.request(
                endpoint: .addMembers(
                    cid: cid,
                    userIds: userIds,
                    mlsBody: nil,
                    noPending: noPending
                )
            ) { result in
                if let apiError = (result.error as? ErmisApiError)
                    ?? ((result.error as? ClientError)?.underlyingError as? ErmisApiError),
                   apiError.type == .alreadyIsMember
                    || apiError.message.contains("member_already_exists_or_invited") {
                    let attributedPending = userIds.count == 1 ? userIds.sorted() : []
                    finishNonMlsAdd(
                        ClientError.AddMembersAlreadyInvitedOrExisting(
                            pendingUserIds: attributedPending,
                            activeMemberUserIds: [],
                            underlyingError: apiError
                        )
                    )
                    return
                }
                finishNonMlsAdd(result.error)
            }
        }

        let preflightQuery = ChannelQuery(cid: cid, pageSize: 0, membersLimit: 100)
        apiClient.request(endpoint: .updateChannel(query: preflightQuery)) { [weak self] result in
            guard let self else {
                finishNonMlsAdd(ClientError.Unexpected("ChannelUpdater deallocated"))
                return
            }
            if case .success(let payload) = result,
               let members = payload.channel.members,
               payload.channel.memberCount <= 100,
               members.count >= payload.channel.memberCount {
                let overlappingMembers = members.filter { member in
                    guard userIds.contains(member.userId) else { return false }
                    guard let role = member.role else { return true }
                    return role != .rejected && role != .skipped
                }
                if !overlappingMembers.isEmpty {
                    let pendingIds = overlappingMembers
                        .filter { $0.role == .pending }
                        .map(\.userId)
                        .sorted()
                    let activeIds = overlappingMembers
                        .filter { $0.role != .pending }
                        .map(\.userId)
                        .sorted()
                    self.database.write({ session in
                        _ = try session.saveChannel(payload: payload.channel, query: nil, cache: nil)
                    }, completion: { _ in
                        finishNonMlsAdd(
                            ClientError.AddMembersAlreadyInvitedOrExisting(
                                pendingUserIds: pendingIds,
                                activeMemberUserIds: activeIds
                            )
                        )
                    })
                    return
                }
            }
            performNonMlsAdd()
        }
    }

    /// Remove users to the channel as members.
    /// - Parameters:
    ///   - currentUserId: the id of the current user.
    ///   - cid: The Id of the channel where you want to remove the users.
    ///   - userIds: User ids to remove from the channel.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func removeMembers(
        currentUserId: UserId? = nil,
        cid: ChannelId,
        isMlsEnabled: Bool,
        userIds: Set<UserId>,
        isSelfLeave: Bool,
        reason: String? = nil,
        completion: ((Error?) -> Void)? = nil
    ) {
        if isSelfLeave {
            let leftRequestedAt = Date()
            let api = self.apiClient
            let repo = self.e2eRepository
            api.fetchServerCapabilities { capabilities in
                let body: LeaveChannelRequestBody
                if capabilities.features.selfRemoveImplicit {
                    body = LeaveChannelRequestBody.implicitSelfRemove(reason: reason)
                } else {
                    let fallbackMembers: [String]
                    if !userIds.isEmpty {
                        fallbackMembers = Array(userIds)
                    } else if let selfId = currentUserId ?? repo.mlsClient.userId, !selfId.isEmpty {
                        fallbackMembers = [selfId]
                    } else {
                        fallbackMembers = []
                    }
                    body = LeaveChannelRequestBody(
                        removeMembers: fallbackMembers,
                        selfRemove: true,
                        reason: reason
                    )
                }
                if isMlsEnabled {
                    log.info("mls_self_leave stage=request cid=\(cid.rawValue)", subsystems: .mls)
                }
                api.request(endpoint: .removeMembers(cid: cid, userIds: userIds, mlsBody: body)) { result in
                    do {
                        _ = try result.get()
                        if isMlsEnabled {
                            log.info("mls_self_leave stage=ack cid=\(cid.rawValue)", subsystems: .mls)
                            let deleted = try repo.deleteGroupIfNotSuperseded(
                                cid: cid.rawValue,
                                removedAt: leftRequestedAt
                            )
                            log.info(
                                "mls_self_leave stage=\(deleted ? "group_deleted" : "skipped_superseded") cid=\(cid.rawValue)",
                                subsystems: .mls
                            )
                        }
                        completion?(nil)
                    } catch {
                        if isMlsEnabled {
                            log.info("mls_self_leave stage=failed cid=\(cid.rawValue)", subsystems: .mls)
                        }
                        completion?(error)
                    }
                }
            }
            return
        }

        if isMlsEnabled {
            do {
                if try e2eRepository.resumeMembershipMutation(cid: cid, action: "remove", targets: userIds,
                    completion: { completion?($0) }) { return }
            } catch { completion?(error); return }
            guard e2eRepository.tryBeginMembershipPreparation(cid: cid) else {
                completion?(ClientError.Unexpected("Membership operation is already in flight"))
                return
            }
            let finishPreparation: (Error?) -> Void = { [weak e2eRepository] error in
                e2eRepository?.endMembershipPreparation(cid: cid)
                completion?(error)
            }
            verifiedRemovalRoster(cid: cid, targets: userIds) { [weak self] roster in
                guard let self else {
                    finishPreparation(ClientError.Unexpected("ChannelUpdater deallocated"))
                    return
                }
                do {
                    let verified = try roster.get()
                    if verified.allTargetsAbsent {
                        let ghostTargets = userIds.filter { self.e2eRepository.hasAnyMemberLeaf(userIds: [$0], in: cid) }
                        if !ghostTargets.isEmpty {
                            self.e2eRepository.queuePendingRemoveMembers(userIds: ghostTargets, in: cid)
                        }
                        self.e2eRepository.clearMembershipMutationIntent(cid: cid)
                        finishPreparation(nil)
                        return
                    }
                    if verified.allTargetsNonActive && !self.e2eRepository.hasAnyMemberLeaf(userIds: userIds, in: cid) {
                        self.e2eRepository.clearMembershipMutationIntent(cid: cid)
                        let body = LeaveChannelRequestBody(removeMembers: Array(userIds), selfRemove: false)
                        self.apiClient.request(endpoint: .removeMembers(cid: cid, userIds: userIds, mlsBody: body)) {
                            finishPreparation($0.error)
                        }
                        return
                    }
                    try self.e2eRepository.prepareMembershipRemove(cid: cid, targets: userIds, ghosts: verified.ghosts)
                    try self.e2eRepository.resumeMembershipMutation(cid: cid, action: "remove", targets: userIds,
                        completion: finishPreparation)
                } catch { finishPreparation(error) }
            }
            return
        }

        apiClient.request(
            endpoint: .removeMembers(
                cid: cid,
                userIds: userIds
            )
        ) {
            completion?($0.error)
        }
    }

    /// Accept invitation to a channel (`B04` tolerant `AcceptInviteResponseBody` + Welcome-first -> External Join).
    /// - Parameters:
    ///   - cid: A channel identifier of a channel a user was invited to.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func acceptInvite(
        cid: ChannelId,
        completion: ((Error?) -> Void)? = nil
    ) {
        let acceptToken = e2eRepository.beginLocalInviteAccept(in: cid)
        apiClient.request(endpoint: .acceptInvite(cid: cid)) { [weak self] (result: Result<AcceptInviteResponseBody, Error>) in
            guard let self else {
                completion?(result.error)
                return
            }
            switch result {
            case .failure(let error):
                self.e2eRepository.cancelLocalInviteAccept(in: cid, token: acceptToken)
                completion?(error)
            case .success(let response):
                self.e2eRepository.completeAcceptInvite(
                    cid: cid,
                    response: response,
                    acceptToken: acceptToken,
                    completion: completion
                )
            }
        }
    }

    /// Reject invitation to a channel
    /// - Parameters:
    ///   - cid: A channel identifier of a channel a user was invited to.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func rejectInvite(
        cid: ChannelId,
        completion: ((Error?) -> Void)? = nil
    ) {
        let rejectContext = e2eRepository.beginLocalInviteReject(in: cid)
        apiClient.request(endpoint: .rejectInvite(cid: cid)) { [weak self] result in
            if result.error == nil {
                self?.e2eRepository.completeLocalInviteReject(in: cid, context: rejectContext)
            }
            completion?(result.error)
        }
    }

    /// Join a public channel
    /// - Parameters:
    ///   - cid: A channel identifier of a channel a user was invited to.
    ///   - action: A action type: "accept" or "join"
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func joinPublicChannel(
        cid: ChannelId,
        completion: ((Error?) -> Void)? = nil
    ) {
        apiClient.request(endpoint: .joinPublicChannel(cid: cid)) {
            completion?($0.error)
        }
    }

    /// Marks a channel as read
    /// - Parameters:
    ///   - cid: Channel id of the channel to be marked as read
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func markRead(cid: ChannelId, messageId: String?, userId: UserId, completion: ((Error?) -> Void)? = nil) {
        channelRepository.markRead(cid: cid, messageId: messageId, userId: userId, completion: completion)
    }

    /// Marks a subset of the messages of the channel as unread. All the following messages, including the one that is
    /// passed as parameter, will be marked as not read.
    /// - Parameters:
    ///   - cid: The id of the channel to be marked as unread
    ///   - userId: The id of the current user
    ///   - messageId: The id of the first message id that will be marked as unread.
    ///   - lastReadMessageId: The id of the last message that was read.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func markUnread(
        cid: ChannelId,
        userId: UserId,
        from messageId: MessageId,
        lastReadMessageId: MessageId?,
        completion: ((Result<Channel, Error>) -> Void)? = nil
    ) {
        channelRepository.markUnread(
            for: cid,
            userId: userId,
            from: messageId,
            lastReadMessageId: lastReadMessageId,
            completion: completion
        )
    }

    /// Block/unblock current channel.
    /// - Parameters:
    ///   - cid: The id of the channel to be marked as unread
    ///   - isBlocked: The boolean `true` if we want to block this channel, `false` if we want to unblock this channel.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func blocked(cid: ChannelId, isBlocked: Bool, completion: ((Result<Channel, Error>) -> Void)? = nil) {
        apiClient.request(endpoint: .blockChannel(cid: cid, isBlocked: isBlocked), completion: { [weak self] result in
            var channel: Channel?
            var peerUserId: UserId?
            switch result {
            case .success(let channelPayload):
                self?.database.write ({ session in
                    let dto = try session.saveChannel(payload: channelPayload)
                    channel = try dto.asModel()
                    if cid.type == .messaging,
                       let currentUserId = session.currentUser?.user(of: cid.projectId)?.userId {
                        peerUserId = dto.members.first(where: {
                            $0.user.userId != currentUserId && !$0.user.userId.isEmpty
                        })?.user.userId
                    }
                }, completion: { error in
                    if let peerUserId {
                        self?.database.setUserBlocked(isBlocked, userId: peerUserId)
                    }
                    if let channel = channel, error == nil {
                        completion?(.success(channel))
                    } else {
                        completion?(.failure(error ?? ClientError.ChannelNotCreatedYet()))
                    }
                })

            case .failure(let error):
                completion?(.failure(error))
            }
        })
    }

    /// Mutes/unmutes the specific channel.
    /// - Parameters:
    ///   - cid: The channel identifier.
    ///   - muteType: Mute behavior of channel.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func mute(cid: ChannelId, muteType: ChannelMuteType, completion: ((Result<EmptyResponse, Error>) -> Void)? = nil) {
        channelRepository.mute(cid: cid, muteType: muteType, completion: completion)
    }

    /// Pin/Unpin the specific channel.
    /// - Parameters:
    ///   - cid: The channel identifier.
    ///   - isPinned: The boolean value, `true` if we want to pin the channel with given `cid`.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func pinChannel(cid: ChannelId, isPinned: Bool, completion: ((Result<EmptyResponse, Error>) -> Void)? = nil) {
        channelRepository.setPinned(cid: cid, isPinned: isPinned, completion: completion)
    }
    
    func topinChannel(cid: ChannelId, projectId: String, isPinned: Bool, completion: ((Result<EmptyResponse, Error>) -> Void)? = nil) {
        channelRepository.setTopic(cid: cid, projectId: projectId, isEnable: isPinned, completion: completion)
    }

    ///
    /// When slow mode is enabled, users can only send a message every `cooldownDuration` time interval.
    /// `cooldownDuration` is specified in milliseconds
    ///
    /// - Parameters:
    ///   - cid: Channel id of the channel to be marked as read
    ///   - cooldownDuration: Duration of the time interval users have to wait between messages.
    ///   Specified in milliSeconds.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func setCoolDownDuration(cid: ChannelId, cooldownDuration: Int, completion: ((Error?) -> Void)? = nil) {
        let channelquery = ChannelEditDetailPayload(type: .messaging, coolDownDuration: cooldownDuration)
        apiClient.request(endpoint: .coolDownDuration(cid: cid, cooldownDuration: cooldownDuration)) {
            completion?($0.error)
        }
    }

    /// Start watching a channel
    ///
    /// Watching a channel is defined as observing notifications about this channel.
    /// Usually you don't need to call this function since `ChannelController` watches channels
    /// by default.
    ///
    /// - Parameter cid: Channel id of the channel to be watched
    /// - Parameter isInRecoveryMode: Determines whether the SDK is in offline recovery mode
    /// - Parameter completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func startWatching(cid: ChannelId, isInRecoveryMode: Bool, completion: ((Error?) -> Void)? = nil) {
        var query = ChannelQuery(cid: cid)
        let endpoint = Endpoint<ChannelPayload>.updateChannel(query: query)
        let completion: (Result<ChannelPayload, Error>) -> Void = { completion?($0.error) }
        if isInRecoveryMode {
            apiClient.recoveryRequest(endpoint: endpoint, completion: completion)
        } else {
            apiClient.request(endpoint: endpoint, completion: completion)
        }
    }

    /// Stop watching a channel
    ///
    /// Watching a channel is defined as observing notifications about this channel.
    ///
    /// - Parameter cid: Channel id of the channel to stop watching
    /// - Parameter completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func stopWatching(cid: ChannelId, completion: ((Error?) -> Void)? = nil) {
        apiClient.request(endpoint: .stopWatching(cid: cid)) {
            completion?($0.error)
        }
    }

    /// Queries the watchers of a channel.
    ///
    /// - Parameters:
    ///   - query: Query object for watchers. See `ChannelWatcherListQuery`
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func channelWatchers(query: ChannelWatcherListQuery, completion: ((Error?) -> Void)? = nil) {
        apiClient.request(endpoint: .channelWatchers(query: query)) { (result: Result<ChannelPayload, Error>) in
            do {
                let payload = try result.get()
                self.database.write { (session) in
                    if let channel = session.channel(cid: query.cid) {
                        if query.pagination.offset == 0, (payload.watchers?.isEmpty ?? false) {
                            // This is the first page of the watchers, and backend reported empty array
                            // We can clear the existing watchers safely
                            channel.watchers.removeAll()
                        }
                    }
                    // In any case (backend reported another page of watchers or no watchers)
                    // we should save the payload as it's the latest state of the channel
                    try session.saveChannel(payload: payload)
                } completion: { error in
                    completion?(error)
                }
            } catch {
                completion?(error)
            }
        }
    }

    func uploadFile(
        type: AttachmentType,
        localFileURL: URL,
        cid: ChannelId,
        purpose: AttachmentUploadPurpose? = nil,
        progress: ((Double) -> Void)? = nil,
        completion: @escaping ((Result<UploadedAttachment, Error>) -> Void)
    ) {
        do {
            let attachmentFile = try AttachmentFile(url: localFileURL, fileSize: nil)
            let attachment = AnyMessageAttachment(
                id: .init(cid: cid, messageId: "", index: 0), // messageId and index won't be used for uploading
                type: type,
                payload: .init(),
                thumbnailData: nil, // thumbnail data won't be used for uploading
                uploadingState: .init(
                    localFileURL: localFileURL,
                    state: .pendingUpload, // will not be used
                    file: attachmentFile,
                    purpose: purpose
                )
            )
            apiClient.uploadAttachment(attachment, progress: progress, completion: completion)
        } catch {
            completion(.failure(ClientError.InvalidAttachmentFileURL(localFileURL)))
        }
    }
    
    func deleteFile(in cid: ChannelId, url: String, completion: ((Error?) -> Void)? = nil) {
        apiClient.request(endpoint: .deleteFile(cid: cid, url: url), completion: {
            completion?($0.error)
        })
    }
    
    func deleteImage(in cid: ChannelId, url: String, completion: ((Error?) -> Void)? = nil) {
        apiClient.request(endpoint: .deleteImage(cid: cid, url: url), completion: {
            completion?($0.error)
        })
    }

    func promoteMember(in cid: ChannelId, members: [String], completion: ((Error?) -> Void)?) {
        apiClient.request(endpoint: .promoteMembers(cid: cid, memberIds: members), completion: {
            completion?($0.error)
        })
    }

    func demoteMember(in cid: ChannelId, members: [String], completion: ((Error?) -> Void)?) {
        apiClient.request(endpoint: .demoteMembers(cid: cid, memberIds: members), completion: {
            completion?($0.error)
        })
    }

    func banMember(in cid: ChannelId, members: [String], completion: ((Error?) -> Void)?) {
        let targetSet = Set(members)
        var isMlsEnabled = false
        database.viewContext.performAndWait {
            isMlsEnabled = ChannelDTO.load(cid: cid, context: self.database.viewContext)?.mlsEnabled == true
        }
        guard isMlsEnabled, !targetSet.isEmpty else {
            apiClient.request(endpoint: .banMember(members, cid: cid), completion: {
                completion?($0.error)
            })
            return
        }
        do {
            if try e2eRepository.resumeMembershipMutation(cid: cid, action: "ban", targets: targetSet,
                completion: { completion?($0) }) { return }
        } catch {
            completion?(error)
            return
        }
        if !e2eRepository.hasAnyMemberLeaf(userIds: targetSet, in: cid) {
            e2eRepository.clearMembershipMutationIntent(cid: cid)
            apiClient.request(endpoint: .banMember(members, cid: cid), completion: {
                completion?($0.error)
            })
            return
        }
        guard e2eRepository.tryBeginMembershipPreparation(cid: cid) else {
            completion?(ClientError.Unexpected("Membership operation is already in flight"))
            return
        }
        let finishPreparation: (Error?) -> Void = { [weak e2eRepository] error in
            e2eRepository?.endMembershipPreparation(cid: cid)
            completion?(error)
        }
        verifiedRemovalRoster(cid: cid, targets: targetSet) { [weak self] roster in
            guard let self else {
                finishPreparation(ClientError.Unexpected("ChannelUpdater deallocated"))
                return
            }
            do {
                let verified = try roster.get()
                if !self.e2eRepository.hasAnyMemberLeaf(userIds: targetSet, in: cid) {
                    self.e2eRepository.clearMembershipMutationIntent(cid: cid)
                    self.apiClient.request(endpoint: .banMember(members, cid: cid)) {
                        finishPreparation($0.error)
                    }
                    return
                }
                try self.e2eRepository.prepareMembershipBan(cid: cid, targets: targetSet, ghosts: verified.ghosts)
                try self.e2eRepository.resumeMembershipMutation(cid: cid, action: "ban", targets: targetSet,
                    completion: finishPreparation)
            } catch {
                finishPreparation(error)
            }
        }
    }

    func unbanMember(in cid: ChannelId, members: [String], completion: ((Error?) -> Void)?) {
        apiClient.request(endpoint: .unbanMember(members, cid: cid), completion: {
            completion?($0.error)
        })
    }

    func restrictMembers(
        in cid: ChannelId,
        members: [String],
        durationSecs: Int? = nil,
        until: String? = nil,
        completion: ((Error?) -> Void)?
    ) {
        apiClient.request(
            endpoint: .restrictMembers(members, cid: cid, durationSecs: durationSecs, until: until),
            completion: { completion?($0.error) }
        )
    }

    func unrestrictMembers(in cid: ChannelId, members: [String], completion: ((Error?) -> Void)?) {
        apiClient.request(
            endpoint: .unrestrictMembers(members, cid: cid),
            completion: { completion?($0.error) }
        )
    }

    func updateChannelCapabilities(in cid: ChannelId,
                                   capabilities: [String],
                                   completion: ((Error?) -> Void)?) {
        apiClient.request(endpoint:
                .updateChannelCapabilities(cid: cid,
                                           capabilities: capabilities),
                          completion: { [weak self] result in
            switch result {
            case let .success(payload):
                self?.database.write { (session) in
                    try session.saveChannel(payload: payload.channel, query: nil, cache: nil)
                } completion: { _ in
                    completion?(nil)
                }
            case let .failure(error):
                completion?(error)
            }
        })
    }

    func search(payload: ChannelSearchRequestPayload, completion: @escaping (Result<ChannelSearchPayload, Error>) -> Void) {
        apiClient.request(endpoint: .channelSearch(body: payload), completion: { [weak self] result in
            switch result {
            case .success(let searchResultPayload):
                var searchResult = searchResultPayload.searchResult
                if let self,
                   let cid = try? ChannelId(cid: payload.cid),
                   BlockedUserFilter.isGroupChannelCid(payload.cid) {
                    let blockedUserIds = self.database.blockedUserStore.blockedUserIds
                    if !blockedUserIds.isEmpty {
                        var currentUserId: String?
                        self.database.backgroundReadOnlyContext.performAndWait {
                            currentUserId = self.database.backgroundReadOnlyContext.currentUser?.user(of: cid.projectId)?.userId
                        }
                        let originalCount = searchResult.messages.count
                        searchResult.messages = searchResult.messages.filter { msg in
                            !BlockedUserFilter.isHiddenBlockedGroupMessage(
                                cid: payload.cid,
                                senderId: msg.userId,
                                typeRaw: nil,
                                blockedUserIds: blockedUserIds,
                                currentUserId: currentUserId
                            )
                        }
                        let removed = originalCount - searchResult.messages.count
                        if removed > 0 {
                            searchResult.total = max(0, searchResult.total - removed)
                        }
                    }
                }
                completion(.success(searchResult))
            case .failure(let error):
                completion(.failure(error))
            }
        })
    }

    /// Searches messages locally from CoreData for a given channel.
    /// - Parameters:
    ///   - payload: The search request payload containing cid, searchTerm, limit, and offset.
    ///   - completion: Called with the search results from the local database.
    func searchLocal(payload: ChannelSearchRequestPayload, completion: @escaping (Result<ChannelSearchPayload, Error>) -> Void) {
        database.backgroundReadOnlyContext.perform {
            do {
                let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)

                let cidPredicate = NSPredicate(format: "cid == %@", payload.cid)
                // Search in both the plain text field and the decrypted text (for E2E messages)
                let textPredicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
                    NSPredicate(format: "text CONTAINS[cd] %@", payload.searchTerm),
                    NSPredicate(format: "decryptedMessage.text CONTAINS[cd] %@", payload.searchTerm)
                ])

                var subpredicates: [NSPredicate] = [
                    cidPredicate,
                    textPredicate
                ]
                if let cid = try? ChannelId(cid: payload.cid) {
                    let context = self.database.backgroundReadOnlyContext
                    let currentUserId = context.currentUser?.user(of: cid.projectId)?.userId
                    if let blockedPredicate = BlockedUserFilter.blockedUsersPredicate(
                        for: payload.cid,
                        blockedUserIds: context.blockedUserIds,
                        currentUserId: currentUserId
                    ) {
                        subpredicates.append(blockedPredicate)
                    }
                }

                request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: subpredicates)

                request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.createdAt, ascending: false)]

                let totalResults = try self.database.backgroundReadOnlyContext.count(for: request)

                request.fetchOffset = payload.offset
                request.fetchLimit = payload.limit

                let messageDTOs = try self.database.backgroundReadOnlyContext.fetch(request)

                let messages: [ChannelSearchMessagePayload] = messageDTOs.map { dto in
                    let displayText = dto.decryptedMessage?.text ?? dto.text
                    return ChannelSearchMessagePayload(
                        id: dto.id,
                        text: displayText,
                        userId: dto.user.userId,
                        createdAt: dto.createdAt.bridgeDate
                    )
                }

                var result = ChannelSearchPayload()
                result.messages = messages
                result.limit = payload.limit
                result.offset = payload.offset
                result.total = totalResults

                completion(.success(result))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func saveComposerUnsentContent(in cid: ChannelId, content: ComposerContent?) {
        self.database.write { session in
            try session.updateComposerUnsentContent(in: cid, content: content)
        }
    }

    func enableEncryption(in cid: ChannelId, completion: ((Error?) -> Void)? = nil) {
        let currentUserId = e2eRepository.mlsClient.userId ?? ""
        let deviceScope = e2eRepository.mlsClient.currentDeviceId ?? ""
        let canonicalProjectId = KeyPackageIdempotency.validUuidOrNil(cid.projectId) ?? cid.projectId
        let bootstrapScope = MlsBootstrapOperationCoordinator.ScopeKey(
            userId: currentUserId,
            deviceId: deviceScope,
            projectId: canonicalProjectId,
            targetKey: "enable:\(cid.rawValue)"
        )

        // B02-IOS-06: Fail closed on corrupt/unreadable persisted bootstrap evidence BEFORE any
        // KeyPackage consumption or destructive cleanup.
        if e2eRepository.mlsBootstrapCoordinator.isPersistenceUnhealthy {
            completion?(ClientError.Unexpected("mls_bootstrap_persistence_corrupt"))
            return
        }

        // B02-AND-11 & B02-IOS-06: Check for a retained staged enable candidate OR preparation
        // intent BEFORE the ALREADY_ENABLED precheck so an accepted enable whose response dropped
        // or an interrupted preparation can ALWAYS be reconciled!
        let hasRetainedStagedEnable = e2eRepository.mlsBootstrapCoordinator.hasStaged(scope: bootstrapScope)
            || e2eRepository.mlsBootstrapCoordinator.hasPreparationIntent(scope: bootstrapScope)

        var precheckError: Error?
        var requiredRecipientIds: [String]? = nil
        let isDirect = cid.type == .messaging
        if !hasRetainedStagedEnable {
            database.viewContext.performAndWait {
                guard let dto = ChannelDTO.load(cid: cid, context: self.database.viewContext) else {
                    return
                }
                if dto.mlsEnabled {
                    precheckError = ClientError.Unexpected("E2EE is already enabled on this channel.")
                    return
                }
                if cid.type == .topic && dto.gate?.boolValue != true {
                    precheckError = ClientError.Unexpected("Non-gated topics inherit E2EE from their parent channel. Enable E2EE on the parent channel instead.")
                    return
                }
                if isDirect && (dto.membership?.isBlocked == true || dto.members.contains(where: { $0.isBlocked })) {
                    precheckError = ClientError.Unexpected("Unblock this conversation before enabling E2EE.")
                    return
                }
                if isDirect && dto.members.contains(where: { $0.inboxBucket?.lowercased() == "stranger" }) {
                    precheckError = ClientError.Unexpected("The recipient must reply or accept your friend request before enabling E2EE.")
                    return
                }
                if let roleRaw = dto.membership?.channelRoleRaw,
                   roleRaw != MemberRole.owner.rawValue && roleRaw != MemberRole.admin.rawValue {
                    precheckError = ClientError.Unexpected("Only channel owners can enable E2EE.")
                    return
                }
                if isDirect {
                    if dto.members.contains(where: { !$0.isJoined }) {
                        precheckError = ClientError.Unexpected("All members must accept their invites before enabling E2EE.")
                        return
                    }
                    let ids = dto.members.map(\.user.userId)
                    requiredRecipientIds = ids.isEmpty ? nil : ids
                } else {
                    // Q5 = A: Team & gated Topic ignore legacy rejected/skipped/blocked rows (Bellboy excludes them).
                    requiredRecipientIds = nil
                }
            }
            if let precheckError {
                completion?(precheckError)
                return
            }
        }

        // Capture long-lived collaborators directly so deallocating transient `ChannelUpdater`
        // mid-consume/enable/GroupInfo NEVER strands `opToken` (`B02-IOS-07`)!
        let repo = self.e2eRepository
        let db = self.database
        let channelRepo = self.channelRepository

        // B02-IOS-06: Fail closed on orphaned epoch-0 candidates, already-established local groups,
        // or uncertain provider read errors BEFORE consuming KeyPackages!
        if !hasRetainedStagedEnable {
            switch repo.inspectLocalGroupStateForBootstrap(cid: cid) {
            case .established:
                completion?(ClientError.Unexpected("E2EE is already enabled on this channel."))
                return
            case .stagedEpoch0:
                completion?(ClientError.Unexpected("mls_orphaned_epoch0_candidate_without_evidence"))
                return
            case .uncertainError(let loadError):
                completion?(loadError)
                return
            case .absent:
                break
            }
        }

        guard let opToken = repo.mlsBootstrapCoordinator.tryBegin(
            scope: bootstrapScope,
            cid: cid.rawValue
        ) else {
            completion?(ClientError.Unexpected("Enable E2EE operation is already in flight."))
            return
        }

        let isStillOwned: () -> Bool = {
            repo.mlsBootstrapCoordinator.isOwner(opToken)
                && repo.mlsClient.userId == bootstrapScope.userId
                && (repo.mlsClient.currentDeviceId ?? "") == bootstrapScope.deviceId
        }

        // B02-IOS-06, B02-IOS-09 & B02-IOS-10:
        // - Perform serialized exact-candidate installation BEFORE retiring coordinator/UUID!
        // - Preserve creator's epoch-1 decryptability (`mlsFirstDecryptableEpoch = 1`, NEVER
        //   advanced `acceptedEpoch`), write `mlsEpoch = localInstalledEpoch` (1), and choose a
        //   safe pre-enable sync anchor so intervening commits and epoch-1 messages are NEVER
        //   skipped or marked `preJoinHistorical`!
        // - When `needsCatchupSync == true`, hold readiness at `.restoring` until catch-up sync
        //   completes and advances local epoch >= `acceptedEpoch`!
        let finalizeEnabledLocally: (
            MlsBootstrapOperationCoordinator.StagedBootstrap,
            Int,
            Bool
        ) -> Void = { staged, acceptedEpoch, needsCatchupSync in
            guard isStillOwned() else {
                repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                completion?(ClientError.Unexpected("mls_bootstrap_ownership_lost"))
                return
            }
            if needsCatchupSync {
                repo.beginBootstrapCatchup(cid: cid, targetEpoch: UInt64(max(1, acceptedEpoch)))
            }
            let localInstalledEpoch: UInt64
            do {
                localInstalledEpoch = try repo.installAcceptedBootstrapCommit(
                    cid: cid,
                    expectedGroupId: staged.expectedGroupId,
                    expectedRatchetTree: staged.expectedRatchetTree,
                    expectedGroupInfo: staged.expectedGroupInfo,
                    acceptedEpoch: acceptedEpoch,
                    expectedUserId: bootstrapScope.userId,
                    expectedDeviceId: bootstrapScope.deviceId,
                    verifyOwnership: isStillOwned
                )
            } catch {
                _ = repo.mlsBootstrapCoordinator.markAcceptedAwaitingLocalInstall(
                    opToken,
                    acceptedEpoch: acceptedEpoch,
                    needsCatchupSync: needsCatchupSync
                )
                completion?(error)
                return
            }
            let now = Date().bridgeDate
            let skewSafeStart = Date(
                timeIntervalSince1970: Double(max(1_000, staged.startedAtMs - 300_000)) / 1000.0
            )
            db.write { (session) in
                if let channel = session.channel(cid: cid) {
                    channel.mlsEnabled = true
                    channel.mlsEnabledAt = now
                    channel.mlsEpoch = max(1, Int(localInstalledEpoch))
                    // B02-IOS-10: Creator was a member from epoch 1; NEVER advance
                    // `mlsFirstDecryptableEpoch` to `acceptedEpoch` (`N >= 2`)!
                    if let existingFirst = channel.mlsFirstDecryptableEpoch?.int64Value {
                        channel.mlsFirstDecryptableEpoch = NSNumber(value: min(existingFirst, 1))
                    } else {
                        channel.mlsFirstDecryptableEpoch = NSNumber(value: 1)
                    }
                    // Safe pre-enable sync anchor so catch-up sync NEVER skips epoch-1 messages
                    // or intervening commits when no durable cursor exists yet!
                    let safeAnchor = [
                        channel.createdAt.bridgeDate,
                        channel.membership?.memberCreatedAt?.bridgeDate,
                        skewSafeStart
                    ].compactMap { $0 }.min() ?? Date(timeIntervalSince1970: 1)
                    if needsCatchupSync {
                        if channel.mlsGroupJoinedAt == nil || (channel.mlsGroupJoinedAt?.bridgeDate ?? now.bridgeDate) > safeAnchor {
                            channel.mlsGroupJoinedAt = safeAnchor.bridgeDate
                        }
                    } else if channel.mlsGroupJoinedAt == nil {
                        channel.mlsGroupJoinedAt = safeAnchor.bridgeDate
                    }
                    channel.notifyInheritedTopicsOfParentMlsEnabled(enabledAt: now)
                }
            } completion: { writeError in
                if let writeError {
                    _ = repo.mlsBootstrapCoordinator.markAcceptedAwaitingLocalInstall(
                        opToken,
                        acceptedEpoch: acceptedEpoch,
                        needsCatchupSync: needsCatchupSync
                    )
                    DispatchQueue.global(qos: .userInitiated).async {
                        completion?(writeError)
                    }
                    return
                }
                // Release Core Data's `writableContext` queue BEFORE dispatching catch-up
                // `performE2eChannelSync` or caller completion to avoid AB-BA lock inversion
                // between `writableContext` and `MlsScopeLeaseCoordinator` / `MlsMutationExecutor`.
                DispatchQueue.global(qos: .userInitiated).async {
                    if repo.mlsBootstrapCoordinator.complete(opToken), !staged.kpScopeKey.isEmpty {
                        repo.keyPackageIdempotency.retireKey(
                            scopeKey: staged.kpScopeKey,
                            expectedKey: staged.idempotencyKey
                        )
                    }
                    if needsCatchupSync {
                        // #12-audit (ChannelUpdater site 4/6): Enable encryption landed at advanced
                        // epoch; mandatory catch-up sync before releasing bootstrap readiness gate.
                        _ = repo.schedulePostExternalJoinSync(
                            cid: cid,
                            isForeground: true,
                            isBulkBackgroundJoin: false
                        ) {
                            repo.finishBootstrapCatchup(cid: cid, targetEpoch: UInt64(max(1, acceptedEpoch)))
                            completion?(nil)
                        }
                    } else {
                        // #12-audit (ChannelUpdater site 5/6): Enable encryption landed at epoch 1;
                        // route through post-join audit policy + UnifiedSyncScheduler to coalesce cleanly.
                        _ = repo.schedulePostExternalJoinSync(
                            cid: cid,
                            isForeground: repo.isForegroundScope(cid.rawValue),
                            isBulkBackgroundJoin: false
                        )
                        completion?(nil)
                    }
                }
            }
        }

        let reconcileEnableOutcome: (
            MlsBootstrapOperationCoordinator.StagedBootstrap,
            Error?
        ) -> Void = { staged, failureError in
            repo.fetchAuthoritativeGroupInfo(cid: cid) { giResult in
                guard isStillOwned() else {
                    repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                    completion?(ClientError.Unexpected("mls_bootstrap_ownership_lost"))
                    return
                }
                switch giResult {
                case .success(let info):
                    let outcome = MlsBootstrapOperationCoordinator.verifyAuthoritativeGroupInfo(
                        serverGroupInfo: Data(info.groupInfo),
                        serverGroupId: info.groupId.map { Data($0) },
                        serverEpoch: info.epoch,
                        serverGroupGeneration: info.groupGeneration,
                        isStale: info.isStale,
                        expectedGroupInfo: staged.expectedGroupInfo
                    )
                    switch outcome {
                    case .acceptedEpoch1:
                        finalizeEnabledLocally(staged, max(1, info.epoch), false)
                    case .acceptedAdvancedEpoch:
                        finalizeEnabledLocally(staged, max(1, info.epoch), true)
                    case .provenCompetingWinner:
                        // B02-IOS-02: Remove exact staged candidate WHILE opToken is still owned!
                        repo.removeStagedCandidateIfMatches(
                            cid: cid,
                            expectedGroupId: staged.expectedGroupId,
                            expectedRatchetTree: staged.expectedRatchetTree,
                            expectedUserId: bootstrapScope.userId,
                            expectedDeviceId: bootstrapScope.deviceId,
                            verifyOwnership: isStillOwned
                        )
                        if repo.mlsBootstrapCoordinator.complete(opToken), !staged.kpScopeKey.isEmpty {
                            repo.keyPackageIdempotency.retireKey(
                                scopeKey: staged.kpScopeKey,
                                expectedKey: staged.idempotencyKey
                            )
                        }
                        // #12-audit (ChannelUpdater site 6/6): Competing enabler won;
                        // local candidate removed so catch-up sync via UnifiedSyncScheduler is mandatory.
                        _ = repo.schedulePostExternalJoinSync(
                            cid: cid,
                            isForeground: repo.isForegroundScope(cid.rawValue),
                            isBulkBackgroundJoin: false
                        )
                        completion?(nil)
                    case .pending:
                        _ = repo.mlsBootstrapCoordinator.handleTransmissionFailure(
                            opToken,
                            isDefinitePreCommit4xx: false
                        )
                        completion?(failureError ?? ClientError.Unexpected("mls_bootstrap_outcome_pending"))
                    }
                case .failure:
                    _ = repo.mlsBootstrapCoordinator.handleTransmissionFailure(
                        opToken,
                        isDefinitePreCommit4xx: false
                    )
                    completion?(failureError ?? ClientError.Unexpected("mls_bootstrap_outcome_pending"))
                }
            }
        }

        let stageAndTransmitEnable: (String, String, [KeyPackage], [String]?) -> Void = {
            kpScopeKey, idempotencyKey, keyPackages, welcomeTargetUserIds in
            do {
                let prepared = try repo.prepareBootstrapMlsBundle(
                    for: cid,
                    memberKeypackages: keyPackages,
                    expectedUserId: bootstrapScope.userId,
                    expectedDeviceId: bootstrapScope.deviceId,
                    verifyOwnership: isStillOwned
                )
                // #6: Omit redundant bootstrap `commit` on enableEncryption;
                // creator retains & merges its local OpenMLS pending commit via `installAcceptedBootstrapCommit`.
                let body = EnableEncryptionRequestBody(
                    commit: nil,
                    welcome: prepared.commitBundle.welcome ?? Data(),
                    ratchetTree: prepared.ratchetTreeBytes,
                    epoch: prepared.epoch,
                    groupInfo: prepared.groupInfo,
                    welcomeTargetUserIds: welcomeTargetUserIds
                )
                // Test seam (`B02-IOS-06`) to simulate interruption right after native save
                // and before durable staged-record persistence.
                if let hook = repo.onAfterBootstrapPrepareBeforeStagedPersist {
                    try hook(cid)
                }
                let staged = try repo.mlsBootstrapCoordinator.recordStagedTransmissionOrThrow(
                    token: opToken,
                    cid: cid.rawValue,
                    kpScopeKey: kpScopeKey,
                    idempotencyKey: idempotencyKey,
                    payload: body,
                    expectedGroupInfo: prepared.groupInfo,
                    expectedGroupId: prepared.groupId,
                    expectedRatchetTree: prepared.ratchetTreeBytes
                )
                channelRepo.enableEncryption(cid: cid, body: body) { result in
                    guard isStillOwned() else {
                        repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                        completion?(ClientError.Unexpected("mls_bootstrap_ownership_lost"))
                        return
                    }
                    switch result {
                    case .success:
                        reconcileEnableOutcome(staged, nil)
                    case .failure(let error):
                        let isDefinite = KeyPackageIdempotency.isDefinitePreCommitRejection(error)
                        if repo.mlsBootstrapCoordinator.canDeleteOnDefiniteFirstFailure(
                            opToken,
                            isDefinitePreCommit4xx: isDefinite
                        ) {
                            repo.removeStagedCandidateIfMatches(
                                cid: cid,
                                expectedGroupId: prepared.groupId,
                                expectedRatchetTree: prepared.ratchetTreeBytes,
                                expectedUserId: bootstrapScope.userId,
                                expectedDeviceId: bootstrapScope.deviceId,
                                verifyOwnership: isStillOwned
                            )
                        }
                        if repo.mlsBootstrapCoordinator.handleTransmissionFailure(
                            opToken,
                            isDefinitePreCommit4xx: isDefinite
                        ), !kpScopeKey.isEmpty {
                            repo.keyPackageIdempotency.fenceReplayUnavailable(
                                scopeKey: kpScopeKey,
                                expectedKey: idempotencyKey
                            )
                        }
                        completion?(error)
                    }
                }
            } catch let error {
                repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                log.error("Failed to stage enable encryption bootstrap", subsystems: .mls)
                completion?(error)
            }
        }

        if let staged = repo.mlsBootstrapCoordinator.getStaged(scope: bootstrapScope) {
            if staged.acceptedAwaitingLocalInstall {
                finalizeEnabledLocally(staged, staged.acceptedEpoch ?? 1, staged.needsCatchupSync)
                return
            }
            if let stagedBody = staged.payload as? EnableEncryptionRequestBody {
                guard let updatedStaged = repo.mlsBootstrapCoordinator.recordStagedRetry(opToken) else {
                    repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                    completion?(ClientError.Unexpected("mls_bootstrap_persistence_failed"))
                    return
                }
                channelRepo.enableEncryption(cid: cid, body: stagedBody) { result in
                    guard isStillOwned() else {
                        repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                        completion?(ClientError.Unexpected("mls_bootstrap_ownership_lost"))
                        return
                    }
                    switch result {
                    case .success:
                        reconcileEnableOutcome(updatedStaged, nil)
                    case .failure(let error):
                        reconcileEnableOutcome(updatedStaged, error)
                    }
                }
                return
            }
            reconcileEnableOutcome(staged, nil)
            return
        }

        // B02-IOS-06: Deterministic interrupted-preparation recovery for enable with 0 extra KP consume!
        if let prepIntent = repo.mlsBootstrapCoordinator.getPreparationIntent(scope: bootstrapScope) {
            switch repo.inspectLocalGroupStateForBootstrap(cid: cid) {
            case .established:
                repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                completion?(ClientError.Unexpected("E2EE is already enabled on this channel."))
                return
            case .uncertainError(let err):
                repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                completion?(err)
                return
            case .stagedEpoch0(let gid, let tree, _):
                let removed = repo.removeStagedCandidateIfMatches(
                    cid: cid,
                    expectedGroupId: prepIntent.expectedGroupId ?? gid,
                    expectedRatchetTree: prepIntent.expectedRatchetTree ?? tree,
                    expectedUserId: bootstrapScope.userId,
                    expectedDeviceId: bootstrapScope.deviceId,
                    verifyOwnership: isStillOwned
                )
                guard removed else {
                    repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                    completion?(ClientError.Unexpected("mls_interrupted_candidate_cleanup_failed"))
                    return
                }
            case .absent:
                break
            }
            do {
                let recoveredKps = try prepIntent.consumedKeyPackageBytes.map {
                    try KeyPackage.fromBytes(data: Data($0))
                }
                stageAndTransmitEnable(
                    prepIntent.kpScopeKey,
                    prepIntent.idempotencyKey,
                    recoveredKps,
                    prepIntent.welcomeTargetUserIds
                )
            } catch {
                repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                completion?(error)
            }
            return
        }

        repo.consumeKeyPackagesForEnable(
            in: cid,
            targetUserIds: [],
            requiredRecipientIds: requiredRecipientIds,
            projectId: canonicalProjectId,
            completion: { result in
                switch result {
                case .success(let consumeResult):
                    guard isStillOwned() else {
                        repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                        completion?(ClientError.Unexpected("mls_bootstrap_ownership_lost"))
                        return
                    }
                    do {
                        let kpBytes = try consumeResult.keyPackages.map { Array(try $0.toBytes()) }
                        try repo.mlsBootstrapCoordinator.beginPreparationIntent(
                            token: opToken,
                            cid: cid.rawValue,
                            kpScopeKey: consumeResult.kpScopeKey,
                            idempotencyKey: consumeResult.idempotencyKey,
                            consumedKeyPackageBytes: kpBytes,
                            welcomeTargetUserIds: consumeResult.welcomeTargetUserIds
                        )
                        stageAndTransmitEnable(
                            consumeResult.kpScopeKey,
                            consumeResult.idempotencyKey,
                            consumeResult.keyPackages,
                            consumeResult.welcomeTargetUserIds
                        )
                    } catch let error {
                        repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                        log.error("Failed to persist enable preparation intent", subsystems: .mls)
                        completion?(error)
                    }
                case .failure(let error):
                    repo.mlsBootstrapCoordinator.releaseInFlight(opToken)
                    log.error("Consume channel's keypackage failed: \(error)", subsystems: .mls)
                    completion?(error)
                }
            }
        )
    }

    // MARK: - private
    
    private func messagePayload(text: String?, currentUserId: UserId?) -> MessageRequestBody? {
        var messagePayload: MessageRequestBody?
        if let text = text, let currentUserId = currentUserId {
            let userRequestBody = UserRequestBody(
                id: currentUserId,
                name: nil,
                imageURL: nil
            )
            messagePayload = MessageRequestBody(
                id: .newUniqueId,
                user: userRequestBody,
                text: text
            )
            return messagePayload
        }
        return nil
    }
}

// MARK: Topic
extension ChannelUpdater {
    
    /// Adds or edits a topic in the channel.
    /// - Parameters:
    ///  - isUpdate: `true` for `POST /channels/{type}/{id}/topics` edit, `false` for topic creation.
    ///  - query: The channel query used in the request.
    ///  - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func addTopic(isUpdate: Bool, _ query: ChannelQuery, completion: ((Error?) -> Void)? = nil) {
        let sendRequest: (ChannelQuery) -> Void = { [weak self] resolvedQuery in
            self?.apiClient.request(endpoint: .createTopic(isUpdate: isUpdate, query: resolvedQuery)) { [weak self] result in
                switch result {
                case .success(let payload):
                    self?.database.write { session in
                        _ = try session.saveChannel(payload: payload.channel, query: nil, cache: nil)
                    } completion: { _ in
                        completion?(nil)
                    }
                case .failure(let error):
                    completion?(error)
                }
            }
        }

        guard query.channelPayload?.e2eeInviteJoinMode != nil else {
            sendRequest(query)
            return
        }

        if isUpdate, let topicCid = query.topicCid {
            var localMlsEnabled: Bool?
            var localGate: Bool?
            database.viewContext.performAndWait {
                if let dto = ChannelDTO.load(cid: topicCid, context: self.database.viewContext) {
                    localMlsEnabled = dto.mlsEnabled
                    localGate = dto.gate?.boolValue ?? false
                }
            }
            if localMlsEnabled == false {
                completion?(ClientError.Unexpected("e2ee_invite_join_mode requires mls_enabled=true"))
                return
            }
            let effectiveGate = query.channelPayload?.gate ?? localGate
            if effectiveGate == false {
                completion?(ClientError.Unexpected("e2ee_invite_join_mode cannot be updated on non-gated topics"))
                return
            }
        } else if !isUpdate, (query.mlsEnabled != true || query.channelPayload?.gate != true) {
            var sanitized = query
            sanitized.channelPayload?.e2eeInviteJoinMode = nil
            sendRequest(sanitized)
            return
        }

        apiClient.fetchServerCapabilities { capabilities in
            guard capabilities.features.e2eeInviteJoinMode else {
                completion?(ClientError.Unexpected("Server does not support e2ee_invite_join_mode"))
                return
            }
            sendRequest(query)
        }
    }
    
    func closeTopic(_ cid: ChannelId, data: CloseAndReopenTopic, completion: ((Error?) -> Void)? = nil) {
        apiClient.request(endpoint: .closeTopic(cid: cid, data: data)) {
            completion?($0.error)
        }
    }
    
    func reopenTopic(_ cid: ChannelId, data: CloseAndReopenTopic, completion: ((Error?) -> Void)? = nil) {
        apiClient.request(endpoint: .reopenTopic(cid: cid, data: data)) {
            completion?($0.error)
        }
    }
}
