//
// Copyright 2025 Ermis Inc.
//

import Foundation
import ErmisShared

/// The middleware listens for `MemberEvent`s and updates `ChannelDTO`s accordingly.
struct MemberEventMiddleware: EventMiddleware {
    func handle(event: Event, session: DatabaseSession) -> Event? {
        do {
            switch event {
            case let event as MemberUpdatedEventDTO:
                try applyMemberUpdate(payload: event.member, cid: event.cid, topicCids: event.topicCids, session: session)
            case let event as MemberBannedEventDTO:
                try applyMemberUpdate(payload: event.member, cid: event.cid, topicCids: event.topicCids, session: session)
            case let event as MemberUnbannedEventDTO:
                try applyMemberUpdate(payload: event.member, cid: event.cid, topicCids: event.topicCids, session: session)
            case let event as MemberAddedEventDTO:
                let currentUserId = session.currentUser?.user(of: event.cid.projectId)?.userId
                let member = try session.saveMember(payload: event.member, channelId: event.cid)
                if let channel = session.channel(cid: event.cid) {
                    channel.members.insert(member)
                    if currentUserId == event.member.userId {
                        channel.membership = member
                    }
                    insertMemberToMemberListQueries(channel, member)
                }
            case let event as MemberJoinnedEventDTO:
                let currentUserId = session.currentUser?.user(of: event.cid.projectId)?.userId
                let member = try session.saveMember(payload: event.member, channelId: event.cid)
                if let channel = session.channel(cid: event.cid) {
                    channel.members.insert(member)
                    if currentUserId == event.member.userId {
                        channel.membership = member
                    }
                    insertMemberToMemberListQueries(channel, member)
                }
            case let event as MemberRemovedEventDTO:
                guard let channel = session.channel(cid: event.cid) else {
                    break
                }

                let currentUserId = session.currentUser?.user(of: event.cid.projectId)?.userId
                let member = channel.members.first(where: { $0.user.userId == event.member.userId })

                // Mark channel as unread
                session.markChannelAsUnread(cid: event.cid, by: event.member.userId)

                // We remove the member from the channel
                if let member {
                    if event.cid.type == .team, event.payload.channel == nil, member.isJoined {
                        channel.memberCount = max(0, channel.memberCount - 1)
                    }
                    channel.members.remove(member)
                    member.queries.removeAll()
                }
                if currentUserId == event.member.userId || channel.membership?.user.userId == event.member.userId {
                    channel.membership = nil
                    channel.queries.removeAll()
                }

            case let event as MemberPromotedEventDTO:
                guard let channel = session.channel(cid: event.cid) else {
                    // No need to throw ChannelNotFound error here
                    break
                }

                guard let member = channel.members.first(where: { $0.user.userId == event.user.userId }) else {
                    // No need to throw MemberNotFound error here
                    break
                }

                member.channelRoleRaw = MemberRole.moderator.rawValue

                if let membership = channel.membership, membership.user.userId == event.user.userId {
                    channel.membership?.channelRoleRaw = MemberRole.moderator.rawValue
                }

            case let event as MemberDemotedEventDTO:
                guard let channel = session.channel(cid: event.cid) else {
                    // No need to throw ChannelNotFound error here
                    break
                }

                guard let member = channel.members.first(where: { $0.user.userId == event.user.userId }) else {
                    // No need to throw MemberNotFound error here
                    break
                }

                member.channelRoleRaw = MemberRole.member.rawValue

                if let membership = channel.membership, membership.user.userId == event.user.userId {
                    channel.membership?.channelRoleRaw = MemberRole.member.rawValue
                }

            case let event as NotificationChannelCreatedEventDTO:
                let channel = try session.saveChannel(payload: event.channel, query: nil, cache: nil)
                let member = try session.saveMember(payload: event.member, channelId: event.channel.cid)
                channel.membership = member

                insertMemberToMemberListQueries(channel, member)

            case let event as NotificationRemovedFromChannelEventDTO:
                guard let channel = session.channel(cid: event.cid) else {
                    // No need to throw ChannelNotFound error here
                    log.debug("[WebSocket] state=member_removal_skipped reason=channel_missing")
                    break
                }

                guard let member = channel.members.first(where: { $0.user.userId == event.member.userId }) else {
                    // No need to throw MemberNotFound error here
                    log.debug("[WebSocket] state=member_removal_skipped reason=member_missing")
                    break
                }

                // We remove the member from the channel
                channel.members.remove(member)
                // We reset membership since we're no longer a member
                channel.membership = nil

                // If there are any MemberListQueries observing this channel,
                // we need to update them too
                member.queries.removeAll()

            case let event as NotificationInviteAcceptedEventDTO:
                // Read authentication before saveMember/saveUser can attach a user
                // from this event's project to CurrentUserDTO's relationships.
                let currentUserId = session.currentUser?.user(of: event.cid.projectId)?.userId
                let channel = session.channel(cid: event.cid)
                let wasPending = channel?.members.contains {
                    $0.user.userId == event.member.userId && $0.channelRoleRaw == MemberRole.pending.rawValue
                } ?? false
                let member = try session.saveMember(payload: event.member, channelId: event.cid)
                if let channel {
                    channel.members.insert(member)
                    if event.cid.type == .team, event.payload.channel == nil, member.isJoined {
                        if wasPending, channel.memberCount < Int64.max {
                            channel.memberCount += 1
                        }
                        let knownJoined = channel.members.reduce(0) { $0 + ($1.isJoined ? 1 : 0) }
                        channel.memberCount = max(channel.memberCount, Int64(knownJoined))
                    }
                    insertMemberToMemberListQueries(channel, member)

                    // A removal clears membership. Match the authenticated project user
                    // so acceptance on another device restores this account's membership.
                    if currentUserId == member.user.userId || channel.membership?.user.userId == member.user.userId {
                        channel.membership = member
                    }
                }
            case let event as NotificationInviteSkippedEventDTO:
                let member = try session.saveMember(payload: event.member, channelId: event.cid)
                let channel = try session.channel(cid: event.cid)
                if channel?.membership?.user.userId == member.user.userId {
                    channel?.membership = member
                }
            case let event as NotificationInviteRejectedEventDTO:
                let currentUserId = session.currentUser?.user(of: event.cid.projectId)?.userId
                let channel = try session.channel(cid: event.cid)
                let member = try session.saveMember(payload: event.member, channelId: event.cid)
                channel?.members.remove(member)
                if currentUserId == event.member.userId || channel?.membership?.user.userId == event.member.userId {
                    channel?.membership = nil
                    channel?.queries.removeAll()
                }
                member.queries.removeAll()
            case let event as NotificationInviteMessagingRejectedEventDTO:
                let member = try session.saveMember(payload: event.member, channelId: event.cid)
                let channel = try session.channel(cid: event.cid)
                if channel?.membership?.user.userId == member.user.userId {
                    channel?.membership = member
                }
            case let event as NotificationInvitedEventDTO:
                guard let channel = session.channel(cid: event.cid) else {
                    // No need to throw ChannelNotFound error here
                    break
                }
                let member = try session.saveMember(payload: event.member, channelId: event.cid)
                channel.membership = member

                insertMemberToMemberListQueries(channel, member)

            case let event as NotificationInviteCanceledEvent:
                let currentUserId = session.currentUser?.user(of: event.cid.projectId)?.userId
                let affectedCids = [event.cid] + event.topicCids
                for affectedCid in affectedCids {
                    guard let channel = session.channel(cid: affectedCid) else { continue }
                    if let member = channel.members.first(where: { $0.user.userId == event.targetUserId }) {
                        channel.members.remove(member)
                        member.queries.removeAll()
                    }
                    if currentUserId == event.targetUserId || channel.membership?.user.userId == event.targetUserId {
                        channel.membership = nil
                        channel.queries.removeAll()
                    }
                }

            default:
                break
            }
        } catch {
            log.error("Failed to update channel members in the database, error: \(error)")
        }

        return event
    }

    private func applyMemberUpdate(
        payload: MemberPayload,
        cid: ChannelId,
        topicCids: [ChannelId],
        session: DatabaseSession
    ) throws {
        let currentUserId = session.currentUser?.user(of: cid.projectId)?.userId
        var affectedCids: [ChannelId] = [cid]
        for topicCid in topicCids where topicCid != cid {
            affectedCids.append(topicCid)
        }
        for targetCid in affectedCids {
            let member = try session.saveMember(payload: payload, channelId: targetCid)
            if let channel = session.channel(cid: targetCid) {
                channel.members.insert(member)
                if currentUserId == payload.userId {
                    channel.membership = member
                    // Mark ChannelDTO dirty so ChannelListController FRC and ChannelController re-evaluate ban/mute/role changes immediately.
                    channel.willChangeValue(for: \.updatedAt)
                    channel.didChangeValue(for: \.updatedAt)
                }
            }
        }
    }

    private func insertMemberToMemberListQueries(_ channel: ChannelDTO, _ member: MemberDTO) {
        // If there are any `MemberListQuery`s observing this Channel
        // without any filters (so the query observes all members)
        // the new Member should be linked to them too
        // so `MemberListController` works as expected
        // To make it work with queries with filters, we need to mirror `ChannelListController` logic
        // `shouldListUpdatedChannel` and such
        channel.memberListQueries.filter { $0.filterJSONData == nil }.forEach {
            $0.members.insert(member)
        }
    }
}
