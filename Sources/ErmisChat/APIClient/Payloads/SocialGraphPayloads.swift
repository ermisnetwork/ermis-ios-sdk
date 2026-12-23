//
// Copyright 2026 Ermis Inc.
//

import Foundation

public struct UserProfileSnapshotPayload: Codable, Equatable {
    public let name: String?
    public let avatar: String?
    public let v: Int64

    public init(name: String? = nil, avatar: String? = nil, v: Int64 = 0) {
        self.name = name
        self.avatar = avatar
        self.v = v
    }

    enum CodingKeys: String, CodingKey {
        case name
        case avatar
        case v
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decodeIfPresent(String.self, forKey: .name)
        self.avatar = try container.decodeIfPresent(String.self, forKey: .avatar)
        self.v = try container.decodeIfPresent(Int64.self, forKey: .v) ?? 0
    }
}

public struct FriendItemPayload: Codable, Equatable {
    public let userId: String
    public let since: String
    public let online: Bool

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case since
        case online
    }
}

public struct ListFriendsPayload: Codable, Equatable {
    public let friends: [FriendItemPayload]
    public let nextCursor: String?
    public let total: Int
    public let users: [String: UserProfileSnapshotPayload]?

    enum CodingKeys: String, CodingKey {
        case friends
        case nextCursor = "next_cursor"
        case total
        case users
    }

    public init(
        friends: [FriendItemPayload],
        nextCursor: String? = nil,
        total: Int,
        users: [String: UserProfileSnapshotPayload]? = nil
    ) {
        self.friends = friends
        self.nextCursor = nextCursor
        self.total = total
        self.users = users
    }
}

public struct FriendRequestPayload: Codable, Equatable {
    public let id: String
    public let projectId: String
    public let senderId: String
    public let receiverId: String
    public let status: String
    public let message: String?
    public let createdAt: String
    public let updatedAt: String
    public let resolvedAt: String?

    enum CodingKeys: String, CodingKey {
        case id
        case projectId = "project_id"
        case senderId = "sender_id"
        case receiverId = "receiver_id"
        case status
        case message
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case resolvedAt = "resolved_at"
    }
}

public struct ListFriendRequestsPayload: Codable, Equatable {
    public let requests: [FriendRequestPayload]
    public let nextCursor: String?
    public let users: [String: UserProfileSnapshotPayload]?

    enum CodingKeys: String, CodingKey {
        case requests
        case nextCursor = "next_cursor"
        case users
    }

    public init(
        requests: [FriendRequestPayload],
        nextCursor: String? = nil,
        users: [String: UserProfileSnapshotPayload]? = nil
    ) {
        self.requests = requests
        self.nextCursor = nextCursor
        self.users = users
    }
}

public struct SendFriendRequestBody: Encodable {
    public let targetUserId: String
    public let message: String?
    public let projectId: String?

    enum CodingKeys: String, CodingKey {
        case targetUserId = "target_user_id"
        case message
        case projectId = "project_id"
    }
}

public struct SendFriendRequestPayload: Codable, Equatable {
    public let outcome: String
    public let request: FriendRequestPayload?
}

public struct FriendRequestActionPayload: Codable, Equatable {
    public let request: FriendRequestPayload
}

public struct UnfriendPayload: Codable, Equatable {
    public let removed: Bool
    public let userId: String

    enum CodingKeys: String, CodingKey {
        case removed
        case userId = "user_id"
    }
}

public struct BlockedUserPayload: Codable, Equatable {
    public let projectId: String?
    public let blockerId: String
    public let blockedId: String
    public let createdAt: String

    enum CodingKeys: String, CodingKey {
        case projectId = "project_id"
        case blockerId = "blocker_id"
        case blockedId = "blocked_id"
        case createdAt = "created_at"
    }

    public init(
        projectId: String? = nil,
        blockerId: String,
        blockedId: String,
        createdAt: String
    ) {
        self.projectId = projectId
        self.blockerId = blockerId
        self.blockedId = blockedId
        self.createdAt = createdAt
    }
}

public struct ListBlocksPayload: Codable, Equatable {
    public let blocks: [BlockedUserPayload]
    public let users: [String: UserProfileSnapshotPayload]?

    public init(
        blocks: [BlockedUserPayload],
        users: [String: UserProfileSnapshotPayload]? = nil
    ) {
        self.blocks = blocks
        self.users = users
    }
}

public struct BlockActionPayload: Codable, Equatable {
    public let blocked: Bool
    public let userId: String

    enum CodingKeys: String, CodingKey {
        case blocked
        case userId = "user_id"
    }
}

public struct UserPrivacySettingsPayload: Codable, Equatable {
    public let callPrivacy: String
    public let messagePrivacy: String

    enum CodingKeys: String, CodingKey {
        case callPrivacy = "call_privacy"
        case messagePrivacy = "message_privacy"
    }
}

public struct UpdatePrivacySettingsBody: Encodable {
    public let callPrivacy: String?
    public let messagePrivacy: String?

    enum CodingKeys: String, CodingKey {
        case callPrivacy = "call_privacy"
        case messagePrivacy = "message_privacy"
    }
}

public struct SentGroupInvitePayload: Codable, Equatable {
    public let cid: String
    public let channelId: String?
    public let channelType: String?
    public let channelName: String
    public let targetUserId: String
    public let invitedBy: String?
    public let mlsEnabled: Bool
    public let createdAt: String

    enum CodingKeys: String, CodingKey {
        case cid
        case channelId = "channel_id"
        case channelType = "channel_type"
        case channelName = "channel_name"
        case targetUserId = "target_user_id"
        case invitedBy = "invited_by"
        case mlsEnabled = "mls_enabled"
        case createdAt = "created_at"
    }

    public init(
        cid: String,
        channelId: String? = nil,
        channelType: String? = nil,
        channelName: String,
        targetUserId: String,
        invitedBy: String? = nil,
        mlsEnabled: Bool = false,
        createdAt: String
    ) {
        self.cid = cid
        self.channelId = channelId
        self.channelType = channelType
        self.channelName = channelName
        self.targetUserId = targetUserId
        self.invitedBy = invitedBy
        self.mlsEnabled = mlsEnabled
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.cid = try container.decode(String.self, forKey: .cid)
        self.channelId = try container.decodeIfPresent(String.self, forKey: .channelId)
        self.channelType = try container.decodeIfPresent(String.self, forKey: .channelType)
        self.channelName = try container.decodeIfPresent(String.self, forKey: .channelName) ?? ""
        self.targetUserId = try container.decode(String.self, forKey: .targetUserId)
        self.invitedBy = try container.decodeIfPresent(String.self, forKey: .invitedBy)
        self.mlsEnabled = try container.decodeIfPresent(Bool.self, forKey: .mlsEnabled) ?? false
        self.createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
    }
}

public struct ListSentGroupInvitesPayload: Codable, Equatable {
    public let invites: [SentGroupInvitePayload]
    public let users: [String: UserProfileSnapshotPayload]?

    public init(
        invites: [SentGroupInvitePayload],
        users: [String: UserProfileSnapshotPayload]? = nil
    ) {
        self.invites = invites
        self.users = users
    }
}

public struct CancelGroupInviteBody: Encodable {
    public let targetUserId: String

    enum CodingKeys: String, CodingKey {
        case targetUserId = "target_user_id"
    }
}

public struct CancelGroupInvitePayload: Codable, Equatable {
    public let canceled: Bool
    public let cid: String
    public let targetUserId: String

    enum CodingKeys: String, CodingKey {
        case canceled
        case cid
        case targetUserId = "target_user_id"
    }
}

// MARK: - PA2 User Discovery Settings & Authoritative Search Payloads

public struct UserDiscoverySettingsPayload: Codable, Equatable {
    public let username: String?
    public let discoverByEmail: Bool
    public let discoverByPhone: Bool
    public let inviteCode: String

    enum CodingKeys: String, CodingKey {
        case username
        case discoverByEmail = "discover_by_email"
        case discoverByPhone = "discover_by_phone"
        case inviteCode = "invite_code"
    }

    public init(
        username: String?,
        discoverByEmail: Bool,
        discoverByPhone: Bool,
        inviteCode: String
    ) {
        self.username = username
        self.discoverByEmail = discoverByEmail
        self.discoverByPhone = discoverByPhone
        self.inviteCode = inviteCode
    }
}

public struct UpdateDiscoverySettingsBody: Encodable {
    public let username: String?
    public let discoverByEmail: Bool?
    public let discoverByPhone: Bool?
    public let rotateInviteCode: Bool?

    enum CodingKeys: String, CodingKey {
        case username
        case discoverByEmail = "discover_by_email"
        case discoverByPhone = "discover_by_phone"
        case rotateInviteCode = "rotate_invite_code"
    }

    public init(
        username: String? = nil,
        discoverByEmail: Bool? = nil,
        discoverByPhone: Bool? = nil,
        rotateInviteCode: Bool? = nil
    ) {
        self.username = username
        self.discoverByEmail = discoverByEmail
        self.discoverByPhone = discoverByPhone
        self.rotateInviteCode = rotateInviteCode
    }
}

public struct DiscoveryUserPayload: Codable, Equatable {
    public let id: String
    public let projectId: String?
    public let name: String?
    public let avatar: String?
    public let aboutMe: String?
    public let username: String?
    public let email: String?
    public let phone: String?

    enum CodingKeys: String, CodingKey {
        case id
        case projectId = "project_id"
        case name
        case avatar
        case aboutMe = "about_me"
        case username
        case email
        case phone
    }

    public var imageURL: URL? {
        guard let avatar, !avatar.isEmpty else { return nil }
        return URL(string: avatar)
    }

    public var displayName: String {
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        if let username, !username.isEmpty {
            return "@\(username)"
        }
        return id
    }
}

public struct DiscoveryUserListPayload: Codable, Equatable {
    public let data: [DiscoveryUserPayload]
    public let page: Int?
    public let count: Int?
    public let pageCount: Int?
    public let total: Int?

    enum CodingKeys: String, CodingKey {
        case data
        case page
        case count
        case pageCount = "page_count"
        case total
    }
}
