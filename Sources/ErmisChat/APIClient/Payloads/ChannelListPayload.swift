//
// Copyright 2025 Ermis Inc.
//

import Foundation

struct ChannelListPayload {
    /// A list of channels response (see `ChannelQuery`).
    let channels: [ChannelPayload]
    let users: [String: UserProfileSnapshotPayload]?
    var sessionOwner: (() throws -> Void)? = nil
    var metadataComplete = true

    init(
        channels: [ChannelPayload],
        users: [String: UserProfileSnapshotPayload]? = nil,
        sessionOwner: (() throws -> Void)? = nil,
        metadataComplete: Bool = true
    ) {
        self.channels = channels
        self.users = users
        self.sessionOwner = sessionOwner
        self.metadataComplete = metadataComplete
    }
}

extension ChannelListPayload: Decodable {
    enum CodingKeys: String, CodingKey {
        case channels
        case users
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let channels = try container.decodeArrayIgnoringFailures([ChannelPayload].self, forKey: .channels)
        let users = try container.decodeIfPresent([String: UserProfileSnapshotPayload].self, forKey: .users)
        self.init(channels: channels, users: users)
        let count = try container.nestedUnkeyedContainer(forKey: .channels).count
        metadataComplete = count == channels.count && channels.allSatisfy(\.metadataComplete)
    }
}

struct ChannelPayload {
    let channel: ChannelDetailPayload

    let watcherCount: Int?

    let watchers: [UserPayload]?

    let membership: MemberPayload?

    let messages: [MessagePayload]

    let pinnedMessages: [MessagePayload]?

    let channelReads: [ChannelReadPayload]

    let isHidden: Bool?

    let isPinned: Bool?
    
    let topics: [ChannelPayload]?
    let users: [String: UserProfileSnapshotPayload]?
    var metadataComplete = true
    /// Additive inline canonical receipt returned on `POST /v1/e2ee/channels/{type}/{id}/external_join` `200 OK` (`B06`).
    let externalJoinReceipt: InlineExternalJoinReceiptPayload?
    /// Additive server-authored canonical acceptance cursor returned on `POST /v1/e2ee/channels/{type}/{id}/external_join` `200 OK` (`B06`).
    let acceptanceCursor: ExternalJoinAcceptanceCursorPayload?

    init(
        channel: ChannelDetailPayload,
        watcherCount: Int?,
        watchers: [UserPayload]?,
        membership: MemberPayload?,
        messages: [MessagePayload],
        pinnedMessages: [MessagePayload]?,
        channelReads: [ChannelReadPayload],
        isHidden: Bool?,
        isPinned: Bool?,
        topics: [ChannelPayload]?,
        users: [String: UserProfileSnapshotPayload]? = nil,
        metadataComplete: Bool = true,
        externalJoinReceipt: InlineExternalJoinReceiptPayload? = nil,
        acceptanceCursor: ExternalJoinAcceptanceCursorPayload? = nil
    ) {
        self.channel = channel
        self.watcherCount = watcherCount
        self.watchers = watchers
        self.membership = membership
        self.messages = messages
        self.pinnedMessages = pinnedMessages
        self.channelReads = channelReads
        self.isHidden = isHidden
        self.isPinned = isPinned
        self.topics = topics
        self.users = users
        self.metadataComplete = metadataComplete
        self.externalJoinReceipt = externalJoinReceipt
        self.acceptanceCursor = acceptanceCursor
    }
}

extension ChannelPayload {
    /// Returns the newest message from `messages` in O(1) assuming messages are sorted by `createdAt`.
    var newestMessage: MessagePayload? {
        guard let first = messages.first, let last = messages.last else { return nil }

        return first.createdAt > last.createdAt ? first : last
    }
}

extension ChannelPayload: Decodable {
    enum CodingKeys: String, CodingKey {
        case channel
        case messages
        case pinnedMessages = "pinned_messages"
        case channelReads = "read"
        case members
        case watchers
        case membership
        case watcherCount = "watcher_count"
        case hidden
        case isPinned = "is_pinned"
        case topics
        case users
        case externalJoinReceipt = "external_join_receipt"
        case acceptanceCursor = "acceptance_cursor"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let topics = try container.decodeArrayIfPresentIgnoringFailures([ChannelPayload].self, forKey: .topics)
        let users = try container.decodeIfPresent([String: UserProfileSnapshotPayload].self, forKey: .users)
        let externalJoinReceipt = (try? container.decodeIfPresent(InlineExternalJoinReceiptPayload.self, forKey: .externalJoinReceipt)) ?? nil
        let acceptanceCursor = (try? container.decodeIfPresent(ExternalJoinAcceptanceCursorPayload.self, forKey: .acceptanceCursor)) ?? nil

        self.init(
            channel: try container.decode(ChannelDetailPayload.self, forKey: .channel),
            watcherCount: try container.decodeIfPresent(Int.self, forKey: .watcherCount),
            watchers: try container.decodeArrayIfPresentIgnoringFailures([UserPayload].self, forKey: .watchers),
            membership: try container.decodeIfPresent(MemberPayload.self, forKey: .membership),
            messages: try container.decodeArrayIfPresentIgnoringFailures([MessagePayload].self, forKey: .messages) ?? [],
            pinnedMessages: try container.decodeArrayIfPresentIgnoringFailures([MessagePayload].self, forKey: .pinnedMessages),
            channelReads: try container.decodeArrayIfPresentIgnoringFailures([ChannelReadPayload].self, forKey: .channelReads) ?? [],
            isHidden: try container.decodeIfPresent(Bool.self, forKey: .hidden),
            isPinned: try container.decodeIfPresent(Bool.self, forKey: .isPinned),
            topics: topics,
            users: users,
            externalJoinReceipt: externalJoinReceipt,
            acceptanceCursor: acceptanceCursor
        )
        if container.contains(.topics), try !container.decodeNil(forKey: .topics) {
            metadataComplete = try container.nestedUnkeyedContainer(forKey: .topics).count == topics?.count
                && (topics ?? []).allSatisfy(\.metadataComplete)
        }
    }
}

struct ChannelDetailPayload {
    let cid: ChannelId
    
    let parentcid: ChannelId?

    let name: String?

    let cDescription: String?

    let imageURL: URL?
    let saveMessage: Bool?

    /// A channel type.
    let typeRawValue: String

    /// The last message date.
    let lastMessageAt: Date?
    /// A channel created date.
    let createdAt: Date
    /// A channel deleted date.
    let deletedAt: Date?
    /// A channel updated date.
    let updatedAt: Date
    /// A channel truncated date.
    let truncatedAt: Date?
    /// A creator of the channel.
    let createdBy: UserPayload?
    /// A config.
    let config: ChannelConfig?
    /// The list of actions that the current user can perform in a channel.
    /// It is optional, since not all events contain the own capabilities property for performance reasons.
    let ownCapabilities: [String]?

    let memberCapabilities: [String]?

    let filterWords: [String]?

    /// Checks if the channel is hidden.
    /// Backend only sends this field for `QueryChannel` and `QueryChannels` API calls,
    /// but not for events.
    /// Missing `hidden` field doesn't mean `false` for this reason.
    let isHidden: Bool?
    /// Channel public or private
    let isPublic: Bool?

    let members: [MemberPayload]?

    let memberCount: Int

    /// A list of users to invite in the channel.
    let invitedMembers: [MemberPayload] = [] // TODO?

    /// The team the channel belongs to. You need to enable multi-tenancy if you want to use this, else it'll be nil.
    let team: TeamId?

    /// Cooldown duration for the channel, if it's in slow mode.
    /// This value will be 0 if the channel is not in slow mode.
    let cooldownDuration: Int
    
    let topicsEnabled: Bool?
    
    let isClosedTopic: Bool?

    // E2e
    let mlsEnabled: Bool
    let mlsEnabledAt: Date?
    let mlsEpoch: Int?
    var e2eeGroupId: ChannelId? = nil
    var e2eeInviteJoinMode: E2eeInviteJoinMode? = nil
    var e2ee: ChannelE2eeMetadataPayload? = nil
    var gate: Bool? = nil

    public var isDirectMessageChannel: Bool {
        cid.type == .messaging
    }
}

extension ChannelDetailPayload: Decodable {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: ChannelCodingKeys.self)

        self.init(
            cid: try container.decode(ChannelId.self, forKey: .cid),
            parentcid: try container.decodeIfPresent(ChannelId.self, forKey: .parentcid),
            name: try container.decodeIfPresent(String.self, forKey: .name),
            cDescription: try container.decodeIfPresent(String.self, forKey: .cDescription),
            // Unfortunately, the built-in URL decoder fails, if the string is empty. We need to
            // provide custom decoding to handle URL? as expected.
            imageURL: try container.decodeIfPresent(String.self, forKey: .imageURL).flatMap(URL.init(string:)),
            saveMessage: try container.decodeIfPresent(Bool.self, forKey: .saveMessage),
            typeRawValue: try container.decode(String.self, forKey: .typeRawValue),
            lastMessageAt: try? container.decodeIfPresent(Date.self, forKey: .lastMessageAt),
            createdAt: try container.decode(Date.self, forKey: .createdAt),
            deletedAt: try container.decodeIfPresent(Date.self, forKey: .deletedAt),
            updatedAt: try container.decode(Date.self, forKey: .updatedAt),
            truncatedAt: try? container.decodeIfPresent(Date.self, forKey: .truncatedAt),
            createdBy: try container.decodeIfPresent(UserPayload.self, forKey: .createdBy),
            config: try container.decodeIfPresent(ChannelConfig.self, forKey: .config),
            ownCapabilities: try container.decodeIfPresent([String].self, forKey: .ownCapabilities),
            memberCapabilities: try container.decodeIfPresent([String].self, forKey: .memberCapabilities),
            filterWords: try container.decodeIfPresent([String].self, forKey: .filterWords),
            // For `hidden`, we don't fallback to `false`
            // since this field is not sent for all API calls and for events
            // We can't assume anything regarding this flag when it's absent
            isHidden: try container.decodeIfPresent(Bool.self, forKey: .hidden),
            isPublic: try container.decodeIfPresent(Bool.self, forKey: .isPublic),
            members: try container.decodeArrayIfPresentIgnoringFailures([MemberPayload].self, forKey: .members),
            memberCount: try container.decodeIfPresent(Int.self, forKey: .memberCount) ?? 0,
            team: try container.decodeIfPresent(String.self, forKey: .team),
            cooldownDuration: (try container.decodeIfPresent(Int.self, forKey: .cooldownDuration) ?? 0) / 1000,
            topicsEnabled: try container.decodeIfPresent(Bool.self, forKey: .topicsEnabled),
            isClosedTopic: try container.decodeIfPresent(Bool.self, forKey: .isClosedTopic),
            mlsEnabled: try container.decode(Bool.self, forKey: .mlsEnabled),
            mlsEnabledAt: try container.decodeIfPresent(Date.self, forKey: .mlsEnabledAt),
            mlsEpoch: try container.decodeIfPresent(Int.self, forKey: .mlsEpoch),
            e2eeGroupId: try container.decodeIfPresent(ChannelId.self, forKey: .e2eeGroupId),
            e2eeInviteJoinMode: try container.decodeIfPresent(String.self, forKey: .e2eeInviteJoinMode).flatMap(E2eeInviteJoinMode.init(rawValue:)),
            e2ee: try? container.decodeIfPresent(ChannelE2eeMetadataPayload.self, forKey: .e2ee),
            gate: try container.decodeIfPresent(Bool.self, forKey: .gate)
        )
        if let e2eeGroupId, e2eeGroupId != cid, e2eeGroupId != parentcid {
            throw DecodingError.dataCorruptedError(forKey: .e2eeGroupId, in: container,
                debugDescription: "Encrypted channel scope must be the channel or its parent")
        }
        if gate == true, let e2eeGroupId, e2eeGroupId != cid {
            throw DecodingError.dataCorruptedError(forKey: .e2eeGroupId, in: container,
                debugDescription: "Isolated channel scope must be the channel")
        }
    }
}

/// Public GroupInfo status metadata embedded inside `Channel.e2ee.group_info`.
public struct ChannelE2eeGroupInfoStatusPayload: Decodable, Equatable, Sendable {
    public let status: String?
    public let ready: Bool?
    public let epoch: Int?

    public init(status: String? = nil, ready: Bool? = nil, epoch: Int? = nil) {
        self.status = status
        self.ready = ready
        self.epoch = epoch
    }
}

/// Public E2EE relay metadata embedded inside `Channel.e2ee` (`B04`).
public struct ChannelE2eeMetadataPayload: Decodable, Equatable, Sendable {
    public let cid: String?
    public let groupGeneration: UInt64?
    public let epoch: Int?
    public let groupInfo: ChannelE2eeGroupInfoStatusPayload?

    enum CodingKeys: String, CodingKey {
        case cid
        case groupGeneration = "group_generation"
        case epoch
        case groupInfo = "group_info"
    }

    public init(
        cid: String? = nil,
        groupGeneration: UInt64? = nil,
        epoch: Int? = nil,
        groupInfo: ChannelE2eeGroupInfoStatusPayload? = nil
    ) {
        self.cid = cid
        self.groupGeneration = groupGeneration
        self.epoch = epoch
        self.groupInfo = groupInfo
    }
}

/// Tolerant response body for `POST /invites/{type}/{id}/accept` (`B04`).
///
/// Decodes Bellboy's `{ "channel": Channel, "group_generation": 0 }` payload while
/// still succeeding cleanly when an older server returns `{}`, `null`, or an empty HTTP body.
struct AcceptInviteResponseBody: Decodable {
    let channel: ChannelDetailPayload?
    let groupGeneration: UInt64?

    /// Authoritative MLS group generation, preferring top-level `group_generation`
    /// and falling back to `channel.e2ee.groupGeneration`.
    var effectiveGroupGeneration: UInt64? {
        groupGeneration ?? channel?.e2ee?.groupGeneration
    }

    init(channel: ChannelDetailPayload? = nil, groupGeneration: UInt64? = nil) {
        self.channel = channel
        self.groupGeneration = groupGeneration
    }

    enum CodingKeys: String, CodingKey {
        case channel
        case groupGeneration = "group_generation"
    }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer() {
            if single.decodeNil() {
                self.init()
                return
            }
            if (try? single.decode(String.self)) != nil {
                self.init()
                return
            }
        }
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            self.init()
            return
        }
        let decodedChannel: ChannelDetailPayload?
        if let direct = try? container.decodeIfPresent(ChannelDetailPayload.self, forKey: .channel) {
            decodedChannel = direct
        } else if let wrapped = try? container.decodeIfPresent(ChannelPayload.self, forKey: .channel) {
            decodedChannel = wrapped.channel
        } else {
            decodedChannel = nil
        }
        let decodedGeneration = try? container.decodeIfPresent(UInt64.self, forKey: .groupGeneration)
        self.init(channel: decodedChannel, groupGeneration: decodedGeneration)
    }
}

struct ChannelReadPayload: Decodable {
    private enum CodingKeys: String, CodingKey {
        case user
        case lastReadAt = "last_read"
        case lastReadMessageId = "last_read_message_id"
        case unreadMessagesCount = "unread_messages"
    }

    /// A user (see `User`).
    let user: UserPayload
    /// A last read date by the user.
    public let lastReadAt: Date?
    /// Id for the last message the user has read. Nil means the user has never read this channel
    public let lastReadMessageId: MessageId?
    /// Unread message count for the user.
    public let unreadMessagesCount: Int

    init(from decoder: any Decoder) throws {
        let container = try decoder.container( keyedBy: CodingKeys.self)
        self.user = try container.decode(UserPayload.self, forKey: .user)
        self.lastReadAt = try container.decodeIfPresent(Date.self, forKey: .lastReadAt)
        self.lastReadMessageId = try container.decodeIfPresent(MessageId.self, forKey: .lastReadMessageId)
        self.unreadMessagesCount = try container.decode(Int.self, forKey: .unreadMessagesCount)
    }
}

/// A channel config.
public class ChannelConfig: Codable {
    private enum CodingKeys: String, CodingKey {
        case reactionsEnabled = "send-reaction"
        
        case typingEventsEnabled = "typing_events"
        case readEventsEnabled = "read_events"
        case connectEventsEnabled = "connect_events"
        case uploadsEnabled = "uploads"
        case repliesEnabled = "replies"
        case quotesEnabled = "quotes"
        case searchEnabled = "search"
        case mutesEnabled = "mutes"
        case urlEnrichmentEnabled = "url_enrichment"
        case pinEnabled = "pin"
        case messageRetention = "message_retention"
        case maxMessageLength = "max_message_length"
        case commands
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    /// If users are allowed to add reactions to messages. Enabled by default.
    public let reactionsEnabled: Bool
    /// Controls if typing indicators are shown. Enabled by default.
    public let typingEventsEnabled: Bool
    /// Controls whether the chat shows how far you’ve read. Enabled by default.
    public let readEventsEnabled: Bool
    /// Determines if events are fired for connecting and disconnecting to a chat. Enabled by default.
    public let connectEventsEnabled: Bool
    /// Enables uploads.
    public let uploadsEnabled: Bool
    /// Enables message thread replies. Enabled by default.
    public let repliesEnabled: Bool
    /// Enables quoting of messages. Enabled by default.
    public let quotesEnabled: Bool
    /// Controls if messages should be searchable (this is a premium feature). Disabled by default.
    public let searchEnabled: Bool
    /// Determines if users are able to mute other users. Enabled by default.
    public let mutesEnabled: Bool
    /// Determines if URL enrichment enabled to show they as attachments. Enabled by default.
    public let urlEnrichmentEnabled: Bool
    /// Enable pin message. Enable by default.
    public let pinEnabled: Bool
    /// A number of days or infinite. Infinite by default.
    public let messageRetention: String
    /// The max message length. 10000 by default.
    public let maxMessageLength: Int
    /// An array of commands
    public let commands: [Command]
    /// A channel created date.
    public let createdAt: Date
    /// A channel updated date.
    public let updatedAt: Date

    public required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        reactionsEnabled = try container.decode(Bool.self, forKey: .reactionsEnabled)
        typingEventsEnabled = try container.decode(Bool.self, forKey: .typingEventsEnabled)
        readEventsEnabled = try container.decode(Bool.self, forKey: .readEventsEnabled)
        connectEventsEnabled = try container.decode(Bool.self, forKey: .connectEventsEnabled)
        uploadsEnabled = try container.decodeIfPresent(Bool.self, forKey: .uploadsEnabled) ?? false
        repliesEnabled = try container.decode(Bool.self, forKey: .repliesEnabled)
        quotesEnabled = try container.decode(Bool.self, forKey: .quotesEnabled)
        searchEnabled = try container.decode(Bool.self, forKey: .searchEnabled)
        mutesEnabled = try container.decode(Bool.self, forKey: .mutesEnabled)
        urlEnrichmentEnabled = try container.decode(Bool.self, forKey: .urlEnrichmentEnabled)
        pinEnabled = try container.decode(Bool.self, forKey: .pinEnabled)
        messageRetention = try container.decode(String.self, forKey: .messageRetention)
        maxMessageLength = try container.decode(Int.self, forKey: .maxMessageLength)
        let commands = try container.decodeIfPresent([Command].self, forKey: .commands) ?? []
        // We exclude the flag commands since it's not implemented by backend
        // and it'll be removed soon.
        // TODO: Remove this line of code when backend stops sending the `flag` command
        self.commands = commands.filter { $0.name != "flag" }

        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    public required init(
        reactionsEnabled: Bool = true,
        typingEventsEnabled: Bool = true,
        readEventsEnabled: Bool = true,
        connectEventsEnabled: Bool = true,
        uploadsEnabled: Bool = true,
        repliesEnabled: Bool = true,
        quotesEnabled: Bool = true,
        searchEnabled: Bool = true,
        mutesEnabled: Bool = true,
        urlEnrichmentEnabled: Bool = true,
        pinEnabled: Bool = true,
        messageRetention: String = "",
        maxMessageLength: Int = ErmisClientConfig.defaultMaxMessageLength,
        commands: [Command] = [],
        createdAt: Date = .init(),
        updatedAt: Date = .init()
    ) {
        self.reactionsEnabled = reactionsEnabled
        self.typingEventsEnabled = typingEventsEnabled
        self.readEventsEnabled = readEventsEnabled
        self.connectEventsEnabled = connectEventsEnabled
        self.uploadsEnabled = uploadsEnabled
        self.repliesEnabled = repliesEnabled
        self.quotesEnabled = quotesEnabled
        self.searchEnabled = searchEnabled
        self.mutesEnabled = mutesEnabled
        self.urlEnrichmentEnabled = urlEnrichmentEnabled
        self.pinEnabled = pinEnabled
        self.messageRetention = messageRetention
        self.maxMessageLength = maxMessageLength
        self.commands = commands
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
