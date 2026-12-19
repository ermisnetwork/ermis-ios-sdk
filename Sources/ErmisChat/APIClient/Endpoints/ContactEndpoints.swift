//
// Copyright 2025 Ermis Inc.
//

import Foundation

/// Create the endpoint to get user's friend list.
///
/// - Parameters:
///   - projectId: The project identifier.
/// - Returns: The endpoint to get user's friend list.
extension Endpoint {
    static func getFriendContacts(projectId: String?) -> Endpoint<FriendContactListPayload> {
        .init(
            path: .friendContacts,
            method: .post,
            body: [
                "project_id": projectId ?? ""
            ]
        )
    }

    // MARK: - PA2 Social Graph, Global Blocks, Privacy & Group Invite Cancel

    static func getFriends(
        projectId: String?,
        cursor: String? = nil,
        limit: Int? = nil
    ) -> Endpoint<ListFriendsPayload> {
        var query: [String: String] = [:]
        if let projectId, !projectId.isEmpty { query["project_id"] = projectId }
        if let cursor, !cursor.isEmpty { query["cursor"] = cursor }
        if let limit { query["limit"] = String(limit) }
        return .init(
            path: .v1Friends,
            method: .get,
            query: query.isEmpty ? nil : query
        )
    }

    static func getFriendRequests(
        projectId: String?,
        direction: String? = nil,
        cursor: String? = nil,
        limit: Int? = nil
    ) -> Endpoint<ListFriendRequestsPayload> {
        var query: [String: String] = [:]
        if let projectId, !projectId.isEmpty { query["project_id"] = projectId }
        if let direction, !direction.isEmpty {
            switch direction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "sent":
                query["direction"] = "outgoing"
            case "received":
                query["direction"] = "incoming"
            case let normalized:
                query["direction"] = normalized
            }
        }
        if let cursor, !cursor.isEmpty { query["cursor"] = cursor }
        if let limit { query["limit"] = String(limit) }
        return .init(
            path: .v1FriendRequests,
            method: .get,
            query: query.isEmpty ? nil : query
        )
    }

    static func sendFriendRequest(
        targetUserId: String,
        message: String? = nil,
        projectId: String? = nil
    ) -> Endpoint<SendFriendRequestPayload> {
        .init(
            path: .v1FriendRequests,
            method: .post,
            body: SendFriendRequestBody(
                targetUserId: targetUserId,
                message: message,
                projectId: projectId
            )
        )
    }

    static func acceptFriendRequest(
        requestId: String,
        projectId: String? = nil
    ) -> Endpoint<FriendRequestActionPayload> {
        let query = projectId.flatMap { $0.isEmpty ? nil : ["project_id": $0] }
        return .init(
            path: .v1FriendRequestAccept(requestId),
            method: .post,
            query: query,
            body: EmptyBody()
        )
    }

    static func declineFriendRequest(
        requestId: String,
        projectId: String? = nil
    ) -> Endpoint<FriendRequestActionPayload> {
        let query = projectId.flatMap { $0.isEmpty ? nil : ["project_id": $0] }
        return .init(
            path: .v1FriendRequestDecline(requestId),
            method: .post,
            query: query,
            body: EmptyBody()
        )
    }

    static func cancelFriendRequest(
        requestId: String,
        projectId: String? = nil
    ) -> Endpoint<FriendRequestActionPayload> {
        let query = projectId.flatMap { $0.isEmpty ? nil : ["project_id": $0] }
        return .init(
            path: .v1FriendRequestCancel(requestId),
            method: .delete,
            query: query
        )
    }

    static func unfriend(
        userId: String,
        projectId: String? = nil
    ) -> Endpoint<UnfriendPayload> {
        let query = projectId.flatMap { $0.isEmpty ? nil : ["project_id": $0] }
        return .init(
            path: .v1Friend(userId),
            method: .delete,
            query: query
        )
    }

    static func getBlockedUsers(projectId: String? = nil) -> Endpoint<ListBlocksPayload> {
        let query = projectId.flatMap { $0.isEmpty ? nil : ["project_id": $0] }
        return .init(
            path: .v1Blocks,
            method: .get,
            query: query
        )
    }

    static func blockUserGlobal(
        userId: String,
        projectId: String? = nil
    ) -> Endpoint<BlockActionPayload> {
        let query = projectId.flatMap { $0.isEmpty ? nil : ["project_id": $0] }
        return .init(
            path: .v1Block(userId),
            method: .post,
            query: query,
            body: EmptyBody()
        )
    }

    static func unblockUserGlobal(
        userId: String,
        projectId: String? = nil
    ) -> Endpoint<BlockActionPayload> {
        let query = projectId.flatMap { $0.isEmpty ? nil : ["project_id": $0] }
        return .init(
            path: .v1Block(userId),
            method: .delete,
            query: query
        )
    }

    static func getPrivacySettings() -> Endpoint<UserPrivacySettingsPayload> {
        .init(path: .v1UserPrivacy, method: .get)
    }

    static func updatePrivacySettings(
        callPrivacy: String? = nil,
        messagePrivacy: String? = nil
    ) -> Endpoint<UserPrivacySettingsPayload> {
        .init(
            path: .v1UserPrivacy,
            method: .put,
            body: UpdatePrivacySettingsBody(
                callPrivacy: callPrivacy,
                messagePrivacy: messagePrivacy
            )
        )
    }

    static func getSentGroupInvites(
        projectId: String? = nil,
        limit: Int? = nil
    ) -> Endpoint<ListSentGroupInvitesPayload> {
        var query: [String: String] = [:]
        if let projectId, !projectId.isEmpty { query["project_id"] = projectId }
        if let limit { query["limit"] = String(limit) }
        return .init(
            path: .v1SentInvites,
            method: .get,
            query: query.isEmpty ? nil : query
        )
    }

    static func cancelGroupInvite(
        cid: ChannelId,
        targetUserId: String
    ) -> Endpoint<CancelGroupInvitePayload> {
        .init(
            path: .invite(cid: cid, type: "cancel"),
            method: .post,
            body: CancelGroupInviteBody(targetUserId: targetUserId)
        )
    }

    // MARK: - PA2 User Discovery & Invite Code Lookup (USS)

    static func getDiscoverySettings(projectId: String? = nil) -> Endpoint<UserDiscoverySettingsPayload> {
        let query = projectId.flatMap { $0.isEmpty ? nil : ["project_id": $0] }
        return .init(
            path: .userDiscovery,
            method: .get,
            query: query,
            urlType: .auth
        )
    }

    static func updateDiscoverySettings(
        username: String? = nil,
        discoverByEmail: Bool? = nil,
        discoverByPhone: Bool? = nil,
        rotateInviteCode: Bool? = nil,
        projectId: String? = nil
    ) -> Endpoint<UserDiscoverySettingsPayload> {
        let query = projectId.flatMap { $0.isEmpty ? nil : ["project_id": $0] }
        return .init(
            path: .userDiscovery,
            method: .put,
            query: query,
            body: UpdateDiscoverySettingsBody(
                username: username,
                discoverByEmail: discoverByEmail,
                discoverByPhone: discoverByPhone,
                rotateInviteCode: rotateInviteCode
            ),
            urlType: .auth
        )
    }

    static func lookupUserByInviteCode(
        code: String,
        projectId: String? = nil
    ) -> Endpoint<DiscoveryUserPayload> {
        let query = projectId.flatMap { $0.isEmpty ? nil : ["project_id": $0] }
        return .init(
            path: .userByInviteCode(code),
            method: .get,
            query: query,
            urlType: .auth
        )
    }

    static func searchUsersDiscovery(
        query searchTerm: String,
        projectId: String? = nil
    ) -> Endpoint<DiscoveryUserListPayload> {
        var query: [String: String] = ["name": searchTerm]
        if let projectId, !projectId.isEmpty {
            query["project_id"] = projectId
        }
        return .init(
            path: .usersSearch,
            method: .post,
            query: query,
            urlType: .auth
        )
    }
}
