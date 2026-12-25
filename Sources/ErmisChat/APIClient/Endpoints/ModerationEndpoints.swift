//
// Copyright 2025 Ermis Inc.
//

import Foundation

// MARK: - User muting

extension Endpoint {
    /// Create the endpoint to mute a user.
    ///
    /// - Parameters:
    ///   - userId: The user identifier.
    /// - Returns: The endpoint to mute a user.
    static func muteUser(_ userId: UserId) -> Endpoint<EmptyResponse> {
        muteUser(true, with: userId)
    }

    /// Create the endpoint to unmute a user.
    ///
    /// - Parameters:
    ///   - userId: The user identifier.
    /// - Returns: The endpoint to unmute a user.
    static func unmuteUser(_ userId: UserId) -> Endpoint<EmptyResponse> {
        muteUser(false, with: userId)
    }
}

// MARK: - User banning

extension Endpoint {
    /// Create the endpoint to ban a member in channel.
    ///
    /// - Parameters:
    ///   - members: The member identifier list.
    ///   - cid: The channel identifier.
    /// - Returns: The endpoint to ban a member in channel.
    static func banMember(
        _ members: [UserId],
        cid: ChannelId,
        mlsBody: BanMembersRequestBody? = nil
    ) -> Endpoint<EmptyResponse> {
        let body = mlsBody ?? BanMembersRequestBody(banMembers: members)
        return .init(
            path: .channelDetailUpdate(cid: cid),
            method: .post,
            body: body,
            needDeviceId: mlsBody != nil
        )
    }

    /// Create the endpoint to unban a member in channel.
    ///
    /// - Parameters:
    ///   - members: The member identifier list.
    ///   - cid: The channel identifier.
    /// - Returns: The endpoint to unban a member in channel.
    static func unbanMember(_ members: [UserId], cid: ChannelId) -> Endpoint<EmptyResponse> {
        .init(
            path: .channelDetailUpdate(cid: cid),
            method: .post,
            body: [
                "unban_members": members
            ]
        )
    }

    /// Create the endpoint to restrict (Group Admin Mute, M2) members in a channel.
    static func restrictMembers(
        _ members: [UserId],
        cid: ChannelId,
        durationSecs: Int? = nil,
        until: String? = nil
    ) -> Endpoint<EmptyResponse> {
        .init(
            path: .channelDetailUpdate(cid: cid),
            method: .post,
            body: RestrictMembersRequestBody(
                restrictMembers: members,
                durationSecs: durationSecs,
                until: until
            )
        )
    }

    /// Create the endpoint to unrestrict (Admin Unmute, M2) members in a channel.
    static func unrestrictMembers(_ members: [UserId], cid: ChannelId) -> Endpoint<EmptyResponse> {
        .init(
            path: .channelDetailUpdate(cid: cid),
            method: .post,
            body: UnrestrictMembersRequestBody(unrestrictMembers: members)
        )
    }
}

// MARK: - Private

private extension Endpoint {
    static func muteUser(_ mute: Bool, with userId: UserId) -> Endpoint<EmptyResponse> {
        .init(
            path: .muteUser(mute),
            method: .post,
            body: ["target_id": userId]
        )
    }
}
