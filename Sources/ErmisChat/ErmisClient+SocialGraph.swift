//
// Copyright 2026 Ermis Inc.
//

import Foundation

public extension ErmisClient {

    func getFriends(
        cursor: String? = nil,
        limit: Int? = nil,
        completion: @escaping (Result<ListFriendsPayload, Error>) -> Void
    ) {
        let activeProjectId = projectId
        apiClient.request(
            endpoint: .getFriends(projectId: activeProjectId, cursor: cursor, limit: limit)
        ) { [weak self] result in
            if case let .success(payload) = result, let users = payload.users, !users.isEmpty {
                self?.persistProfileSnapshots(users, projectId: activeProjectId)
            }
            completion(result)
        }
    }

    func listFriends(
        cursor: String? = nil,
        limit: Int? = nil,
        completion: @escaping (Result<ListFriendsPayload, Error>) -> Void
    ) {
        getFriends(cursor: cursor, limit: limit, completion: completion)
    }

    func getFriendRequests(
        direction: String? = nil,
        cursor: String? = nil,
        limit: Int? = nil,
        completion: @escaping (Result<ListFriendRequestsPayload, Error>) -> Void
    ) {
        let activeProjectId = projectId
        apiClient.request(
            endpoint: .getFriendRequests(
                projectId: activeProjectId,
                direction: direction,
                cursor: cursor,
                limit: limit
            )
        ) { [weak self] result in
            if case let .success(payload) = result, let users = payload.users, !users.isEmpty {
                self?.persistProfileSnapshots(users, projectId: activeProjectId)
            }
            completion(result)
        }
    }

    func listFriendRequests(
        direction: String? = nil,
        cursor: String? = nil,
        limit: Int? = nil,
        completion: @escaping (Result<ListFriendRequestsPayload, Error>) -> Void
    ) {
        getFriendRequests(direction: direction, cursor: cursor, limit: limit, completion: completion)
    }

    func sendFriendRequest(
        to targetUserId: String,
        message: String? = nil,
        completion: @escaping (Result<SendFriendRequestPayload, Error>) -> Void
    ) {
        apiClient.request(
            endpoint: .sendFriendRequest(
                targetUserId: targetUserId,
                message: message,
                projectId: projectId
            )
        ) { [weak self] result in
            if case let .success(payload) = result {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .ermisFriendRequestsDidChange, object: self)
                    if payload.outcome == "auto_accepted" || payload.outcome == "already_friends" {
                        NotificationCenter.default.post(name: .ermisFriendsDidChange, object: self)
                    }
                }
            }
            completion(result)
        }
    }

    func acceptFriendRequest(
        requestId: String,
        completion: @escaping (Result<FriendRequestActionPayload, Error>) -> Void
    ) {
        apiClient.request(
            endpoint: .acceptFriendRequest(requestId: requestId, projectId: projectId)
        ) { [weak self] result in
            if case .success = result {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .ermisFriendRequestsDidChange, object: self)
                    NotificationCenter.default.post(name: .ermisFriendsDidChange, object: self)
                }
            }
            completion(result)
        }
    }

    func declineFriendRequest(
        requestId: String,
        completion: @escaping (Result<FriendRequestActionPayload, Error>) -> Void
    ) {
        apiClient.request(
            endpoint: .declineFriendRequest(requestId: requestId, projectId: projectId)
        ) { [weak self] result in
            if case .success = result {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .ermisFriendRequestsDidChange, object: self)
                }
            }
            completion(result)
        }
    }

    func rejectFriendRequest(
        requestId: String,
        completion: @escaping (Result<FriendRequestActionPayload, Error>) -> Void
    ) {
        declineFriendRequest(requestId: requestId, completion: completion)
    }

    func cancelFriendRequest(
        requestId: String,
        completion: @escaping (Result<FriendRequestActionPayload, Error>) -> Void
    ) {
        apiClient.request(
            endpoint: .cancelFriendRequest(requestId: requestId, projectId: projectId)
        ) { [weak self] result in
            if case .success = result {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .ermisFriendRequestsDidChange, object: self)
                }
            }
            completion(result)
        }
    }

    func unfriend(
        userId: String,
        completion: @escaping (Result<UnfriendPayload, Error>) -> Void
    ) {
        apiClient.request(
            endpoint: .unfriend(userId: userId, projectId: projectId)
        ) { [weak self] result in
            if case .success = result {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .ermisFriendsDidChange, object: self)
                }
            }
            completion(result)
        }
    }

    func getBlockedUsers(
        completion: @escaping (Result<ListBlocksPayload, Error>) -> Void
    ) {
        let activeProjectId = projectId
        apiClient.request(endpoint: .getBlockedUsers(projectId: activeProjectId)) { [weak self] result in
            if case let .success(payload) = result {
                let ids = Set(payload.blocks.map(\.blockedId))
                self?.databaseContainer.updateBlockedUserIds(ids, authoritative: true)
                if let users = payload.users, !users.isEmpty {
                    self?.persistProfileSnapshots(users, projectId: activeProjectId)
                }
            }
            completion(result)
        }
    }

    func listBlockedUsers(
        completion: @escaping (Result<ListBlocksPayload, Error>) -> Void
    ) {
        getBlockedUsers(completion: completion)
    }

    func blockUserGlobal(
        userId: String,
        completion: @escaping (Result<BlockActionPayload, Error>) -> Void
    ) {
        apiClient.request(
            endpoint: .blockUserGlobal(userId: userId, projectId: projectId)
        ) { [weak self] result in
            if case .success = result {
                self?.databaseContainer.setUserBlocked(true, userId: userId)
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .ermisFriendsDidChange, object: self)
                    NotificationCenter.default.post(name: .ermisFriendRequestsDidChange, object: self)
                }
            }
            completion(result)
        }
    }

    func unblockUserGlobal(
        userId: String,
        completion: @escaping (Result<BlockActionPayload, Error>) -> Void
    ) {
        apiClient.request(
            endpoint: .unblockUserGlobal(userId: userId, projectId: projectId)
        ) { [weak self] result in
            if case .success = result {
                self?.databaseContainer.setUserBlocked(false, userId: userId)
            }
            completion(result)
        }
    }

    func getPrivacySettings(
        completion: @escaping (Result<UserPrivacySettingsPayload, Error>) -> Void
    ) {
        apiClient.request(endpoint: .getPrivacySettings(), completion: completion)
    }

    func updatePrivacySettings(
        callPrivacy: String? = nil,
        messagePrivacy: String? = nil,
        completion: @escaping (Result<UserPrivacySettingsPayload, Error>) -> Void
    ) {
        apiClient.request(
            endpoint: .updatePrivacySettings(
                callPrivacy: callPrivacy,
                messagePrivacy: messagePrivacy
            ),
            completion: completion
        )
    }

    func getDiscoverySettings(
        completion: @escaping (Result<UserDiscoverySettingsPayload, Error>) -> Void
    ) {
        apiClient.request(
            endpoint: .getDiscoverySettings(projectId: projectId),
            completion: completion
        )
    }

    func updateDiscoverySettings(
        username: String? = nil,
        discoverByEmail: Bool? = nil,
        discoverByPhone: Bool? = nil,
        rotateInviteCode: Bool? = nil,
        completion: @escaping (Result<UserDiscoverySettingsPayload, Error>) -> Void
    ) {
        apiClient.request(
            endpoint: .updateDiscoverySettings(
                username: username,
                discoverByEmail: discoverByEmail,
                discoverByPhone: discoverByPhone,
                rotateInviteCode: rotateInviteCode,
                projectId: projectId
            ),
            completion: completion
        )
    }

    func lookupUserByInviteCode(
        _ rawCode: String,
        completion: @escaping (Result<DiscoveryUserPayload, Error>) -> Void
    ) {
        let code = Self.normalizeInviteLookupCode(rawCode)
        apiClient.request(
            endpoint: .lookupUserByInviteCode(code: code, projectId: projectId),
            completion: completion
        )
    }

    func searchUsersDiscovery(
        query rawQuery: String,
        completion: @escaping (Result<[DiscoveryUserPayload], Error>) -> Void
    ) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion(.success([]))
            return
        }
        if let inviteCode = Self.extractInviteCodeIfApplicable(from: trimmed) {
            lookupUserByInviteCode(inviteCode) { result in
                switch result {
                case .success(let user):
                    completion(.success([user]))
                case .failure(let error):
                    let status = (error as? ErmisApiError)?.httpStatusCode
                        ?? ((error as? ClientError)?.underlyingError as? ErmisApiError)?.httpStatusCode
                    if status == 404 {
                        completion(.success([]))
                    } else {
                        completion(.failure(error))
                    }
                }
            }
            return
        }
        apiClient.request(endpoint: .searchUsersDiscovery(query: trimmed, projectId: projectId)) { result in
            switch result {
            case .success(let list):
                completion(.success(list.data))
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    func getSentGroupInvites(
        limit: Int? = nil,
        completion: @escaping (Result<ListSentGroupInvitesPayload, Error>) -> Void
    ) {
        let activeProjectId = projectId
        apiClient.request(
            endpoint: .getSentGroupInvites(projectId: activeProjectId, limit: limit)
        ) { [weak self] result in
            if case let .success(payload) = result, let users = payload.users, !users.isEmpty {
                self?.persistProfileSnapshots(users, projectId: activeProjectId)
            }
            completion(result)
        }
    }

    internal func persistProfileSnapshots(
        _ snapshots: [String: UserProfileSnapshotPayload],
        projectId: String
    ) {
        guard !snapshots.isEmpty else { return }
        databaseContainer.write { session in
            let updated = session.mergeProfileSnapshots(snapshots, projectId: projectId, cache: nil)
            if !updated.isEmpty {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .ermisUserProfilesDidUpdate, object: self)
                }
            }
        }
    }

    func listSentGroupInvites(
        limit: Int? = nil,
        completion: @escaping (Result<ListSentGroupInvitesPayload, Error>) -> Void
    ) {
        getSentGroupInvites(limit: limit, completion: completion)
    }

    func cancelGroupInvite(
        cid: ChannelId,
        targetUserId: String,
        completion: @escaping (Result<CancelGroupInvitePayload, Error>) -> Void
    ) {
        apiClient.request(
            endpoint: .cancelGroupInvite(cid: cid, targetUserId: targetUserId)
        ) { [weak self] result in
            if case .success = result {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .ermisGroupInvitesDidChange, object: self)
                }
            }
            completion(result)
        }
    }

    static func normalizeInviteLookupCode(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("invite:") {
            return String(trimmed.dropFirst("invite:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let range = trimmed.range(of: "/i/", options: .caseInsensitive) {
            return String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    static func extractInviteCodeIfApplicable(from query: String) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("invite:") || lower.contains("/i/") {
            let code = normalizeInviteLookupCode(trimmed)
            return code.isEmpty ? nil : code
        }
        return nil
    }
}
