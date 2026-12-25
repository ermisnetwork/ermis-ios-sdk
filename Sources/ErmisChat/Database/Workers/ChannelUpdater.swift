//
// Copyright 2025 Ermis Inc.
//

import CoreData
import Foundation
import ErmisShared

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

    /// Check a complete current roster before queued MLS leaves enter a commit.
    private func verifiedPendingGhosts(
        cid: ChannelId,
        adding userIds: Set<UserId> = [],
        completion: @escaping (Result<[String], Error>) -> Void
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
                        completion(.failure(
                            ClientError.AddMembersAlreadyInvitedOrExisting(
                                pendingUserIds: pendingIds,
                                activeMemberUserIds: activeIds
                            )
                        ))
                    })
                    return
                }
                let active = Set(members.filter { member in
                    guard let role = member.role else { return true }
                    return role != .rejected && role != .skipped
                }.map(\.userId))
                let queued = self.e2eRepository.getPendingRemoveMemberUserIds(channelCid: cid.rawValue)
                // The roster also verifies inactive Add targets whose earlier Decline was
                // missed. The native composite commit ignores targets with no old leaves.
                let ghosts = Set(queued).union(userIds).subtracting(active).sorted()
                log.info(
                    "[MLS] state=ghost_roster_verified member_count=\(members.count) queued_count=\(queued.count) inactive_count=\(ghosts.count)",
                    subsystems: .mls
                )
                completion(.success(ghosts))
            }
        }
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

        let endpoint: Endpoint<ChannelPayload> = {
            if channelQuery.parentCid != nil {
                return .createTopic(isUpdate: isChannelCreate, query: channelQuery)
            } else {
                return isChannelCreate ? .createChannel(query: channelQuery) :
                    .updateChannel(query: channelQuery)
            }
        }()
        var cid: ChannelId
        if isChannelCreate, channelQuery.mlsEnabled == true {
            let userIds = Array(channelQuery.channelPayload?.members ?? [])
            
            if channelQuery.channelPayload?.type == .messaging {
                let channelId = e2eRepository.hashChannelId(projectId: channelQuery.projectId, userIds: userIds)
                cid = channelId
            } else if let channelId = channelQuery.cid {
                cid = channelId
            } else {
                completion(.failure(ClientError.Unexpected("CID nil when creating channel")))
                return
            }
                        
            e2eRepository.consumeKeyPackagesBatch(targetUserIds: userIds, completion: { [weak self, cid] result in
                guard let self else {
                    return
                }
                switch result {
                case .success(let keyPackages):
                    do {
                        let (commitBundle, ratchetTree, groupInfo, epoch) = try e2eRepository.createChannelMlsBundle(
                            for: cid,
                            memberKeypackages: keyPackages
                        )

                        var updatedQuery = channelQuery
                        updatedQuery.channelPayload?.cid = cid
                        updatedQuery.channelPayload?.commit = commitBundle.commit.uint8Array
                        updatedQuery.channelPayload?.welcome = commitBundle.welcome.flatMap {
                            $0.isEmpty ? nil : $0.uint8Array
                        }
                        updatedQuery.channelPayload?.epoch = epoch
                        updatedQuery.channelPayload?.ratchetTree = ratchetTree.toBytes().uint8Array
                        updatedQuery.channelPayload?.groupInfo = groupInfo.uint8Array
                        updatedQuery.channelPayload?.mlsEnabled = channelQuery.mlsEnabled

                        let e2eEndpoint: Endpoint<ChannelPayload> = .createChannel(query: updatedQuery)

                        apiClient.request(endpoint: e2eEndpoint) { [weak self] result in
                            guard let self else {
                                return
                            }
                            switch result {
                            case .success(let payload):
                                do {
                                    if payload.channel.mlsEnabled {
                                        try e2eRepository.mergePendingCommit(in: cid)
                                    } else {
                                        try? e2eRepository.clearPendingCommit(in: cid)
                                    }
                                    completion(result)
                                } catch {
                                    completion(.failure(error))
                                }
                            case .failure(let error):
                                do {
                                    try e2eRepository.clearPendingCommit(in: cid)
                                } catch (let e) {
                                
                                }
                                completion(.failure(error))

                            }
                        }
                    } catch let error {
                        log.error("Failed to add member to group", subsystems: .mls)
                        completion(.failure(error))
                    }
                case .failure(let error):
                    log.error("Consume channel's keypackage failed: \(error)", subsystems: .mls)
                    completion(.failure(error))
                }
            })
        } else {
            if isInRecoveryMode {
                apiClient.recoveryRequest(endpoint: endpoint, completion: completion)
            } else {
                apiClient.request(endpoint: endpoint, completion: completion)
            }
        }
    }

    /// Updates specific channel with new data.
    /// - Parameters:
    ///   - channelPayload: New channel data.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func updateChannel(channelPayload: ChannelEditDetailPayload, completion: ((Error?) -> Void)? = nil) {
        apiClient.request(endpoint: .updateChannel(channelPayload: channelPayload)) { [weak self] result in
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
    ///   - mlsEnabled: True if the channel with cid has mls enable.
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func addMembers(
        currentUserId: UserId? = nil,
        cid: ChannelId,
        isMlsEnabled: Bool,
        userIds: Set<UserId>,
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
            verifiedPendingGhosts(cid: cid, adding: userIds) { [weak self] roster in
                guard let self else {
                    finishPreparation(ClientError.Unexpected("ChannelUpdater deallocated"))
                    return
                }
                switch roster {
                case .failure(let error): finishPreparation(error)
                case .success(let ghosts):
                    self.e2eRepository.consumeKeyPackagesBatch(targetUserIds: Array(userIds)) { [weak self] packages in
                        guard let self else {
                            finishPreparation(ClientError.Unexpected("ChannelUpdater deallocated"))
                            return
                        }
                        do {
                            let resolvedPackages = try packages.get()
                            if resolvedPackages.isEmpty {
                                // Option B2 (uhm-021): all targets have 0 KeyPackages.
                                // Send a membership-only add_members request (omitting all 5 MLS fields)
                                // so Bellboy adds them as Pending invites without mutating MLS epoch;
                                // they will External Join via GET /group_info after accepting.
                                self.e2eRepository.clearMembershipMutationIntent(cid: cid)
                                self.apiClient.request(
                                    endpoint: .addMembers(
                                        cid: cid,
                                        userIds: userIds,
                                        mlsBody: nil
                                    )
                                ) { result in
                                    if let apiError = (result.error as? ErmisApiError)
                                        ?? ((result.error as? ClientError)?.underlyingError as? ErmisApiError),
                                       apiError.type == .alreadyIsMember
                                        || apiError.message.contains("member_already_exists_or_invited") {
                                        let attributedPending = userIds.count == 1 ? userIds.sorted() : []
                                        finishPreparation(
                                            ClientError.AddMembersAlreadyInvitedOrExisting(
                                                pendingUserIds: attributedPending,
                                                activeMemberUserIds: [],
                                                underlyingError: apiError
                                            )
                                        )
                                        return
                                    }
                                    finishPreparation(result.error)
                                }
                                return
                            }
                            try self.e2eRepository.prepareMembershipAdd(cid: cid, targets: userIds,
                                ghosts: ghosts, keyPackages: resolvedPackages)
                            try self.e2eRepository.resumeMembershipMutation(cid: cid, action: "add", targets: userIds,
                                completion: finishPreparation)
                        } catch { finishPreparation(error) }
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
                    mlsBody: nil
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
        completion: ((Error?) -> Void)? = nil
    ) {
        if isMlsEnabled {
            if isSelfLeave {
                let leftRequestedAt = Date()
                let body = LeaveChannelRequestBody(removeMembers: Array(userIds), selfRemove: true)
                log.info("mls_self_leave stage=request cid=\(cid.rawValue)", subsystems: .mls)
                apiClient.request(endpoint: .removeMembers(cid: cid, userIds: userIds, mlsBody: body)) { [weak self] result in
                    guard let self else { return }
                    do {
                        _ = try result.get()
                        log.info("mls_self_leave stage=ack cid=\(cid.rawValue)", subsystems: .mls)
                        let deleted = try self.e2eRepository.deleteGroupIfNotSuperseded(
                            cid: cid.rawValue,
                            removedAt: leftRequestedAt
                        )
                        log.info(
                            "mls_self_leave stage=\(deleted ? "group_deleted" : "skipped_superseded") cid=\(cid.rawValue)",
                            subsystems: .mls
                        )
                        completion?(nil)
                    } catch {
                        log.info("mls_self_leave stage=failed cid=\(cid.rawValue)", subsystems: .mls)
                        completion?(error)
                    }
                }
                return
            }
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

    /// Accept invitation to a channel
    /// - Parameters:
    ///   - cid: A channel identifier of a channel a user was invited to.
    ///   - action: A action type: "accept" or "join"
    ///   - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    func acceptInvite(
        cid: ChannelId,
        completion: ((Error?) -> Void)? = nil
    ) {
        let acceptToken = e2eRepository.beginLocalInviteAccept(in: cid)
        apiClient.request(endpoint: .acceptInvite(cid: cid)) { [weak self] (result: Result<EmptyResponse, Error>) in
            guard let self else {
                completion?(result.error)
                return
            }
            guard result.error == nil else {
                self.e2eRepository.cancelLocalInviteAccept(in: cid, token: acceptToken)
                completion?(result.error)
                return
            }
            // Fetch accepted membership before the ordered MLS bootstrap even if
            // the realtime accept notification was missed.
            var isMlsEnabled = false
            self.database.viewContext.performAndWait {
                if let dto = ChannelDTO.load(cid: cid, context: self.database.viewContext) {
                    isMlsEnabled = dto.mlsEnabled
                }
            }
            guard isMlsEnabled else {
                self.e2eRepository.cancelLocalInviteAccept(in: cid, token: acceptToken)
                completion?(nil)
                return
            }
            self.e2eRepository.reconcileAcceptedMembership(in: cid, locallyAccepted: true, localAcceptToken: acceptToken)
            completion?(result.error)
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
        var precheckError: Error?
        var requiredRecipientIds: [String]? = nil
        let isDirect = cid.type == .messaging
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

        e2eRepository.consumeKeyPackagesForEnable(
            in: cid,
            targetUserIds: [],
            requiredRecipientIds: requiredRecipientIds,
            completion: { [weak self] result in
                guard let self else {
                    return
                }
                switch result {
                case .success(let consumeResult):
                    do {
                        let (commitBundle, ratchetTree, groupInfo, epoch) = try e2eRepository.createChannelMlsBundle(
                            for: cid,
                            memberKeypackages: consumeResult.keyPackages
                        )
                        // Enable e2e
                        let body = EnableEncryptionRequestBody(commit: commitBundle.commit,
                                                               welcome: commitBundle.welcome ?? Data(),
                                                               ratchetTree: ratchetTree.toBytes(),
                                                               epoch: epoch,
                                                               groupInfo: groupInfo,
                                                               welcomeTargetUserIds: consumeResult.welcomeTargetUserIds)
                        channelRepository.enableEncryption(cid: cid, body: body) { [weak self] result in
                            guard let self else {
                                return
                            }
                            switch result {
                            case .success:
                                do {
                                    try e2eRepository.mergePendingCommit(in: cid)
                                    let now = Date().bridgeDate
                                    self.database.write { (session) in
                                        if let channel = session.channel(cid: cid) {
                                            channel.mlsEnabled = true
                                            channel.mlsEnabledAt = now
                                            channel.mlsEpoch = 1
                                            if channel.mlsGroupJoinedAt == nil {
                                                channel.mlsGroupJoinedAt = now
                                            }
                                            if channel.mlsFirstDecryptableEpoch == nil {
                                                channel.mlsFirstDecryptableEpoch = NSNumber(value: 1)
                                            }
                                            channel.notifyInheritedTopicsOfParentMlsEnabled(enabledAt: now)
                                        }
                                    } completion: { [weak self] writeError in
                                        if writeError == nil {
                                            self?.e2eRepository.performE2eChannelSync(cid: cid)
                                        }
                                        completion?(writeError)
                                    }
                                } catch {
                                    completion?(error)
                                }
                            case .failure(let error):
                                do {
                                    try e2eRepository.clearPendingCommit(in: cid)
                                } catch let clearError {
                                    log.error("Failed to clear pending commit after enableEncryption failure: \(clearError)", subsystems: .mls)
                                }
                                completion?(error)
                            }
                        }
                    } catch let error {
                        log.error("Failed to add member to group", subsystems: .mls)
                        completion?(error)
                    }
                case .failure(let error):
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
    
    /// Adds a new topic to the channel.
    /// - Parameters:
    ///  - query: The channel query used in the request.
    ///  - completion: Called when the API call is finished. Called with `Error` if the remote update fails.
    ///  **Note**: This method is used to create a topic in a parent channel. The parent channel must be specified in the query.
    func addTopic(isUpdate: Bool, _ query: ChannelQuery, completion: ((Error?) -> Void)? = nil) {
        apiClient.request(endpoint: .createTopic(isUpdate: isUpdate, query: query)) {
            completion?($0.error)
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
