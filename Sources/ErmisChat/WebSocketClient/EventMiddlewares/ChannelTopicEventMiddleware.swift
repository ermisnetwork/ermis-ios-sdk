//
// Copyright 2025 Ermis Inc.
//

import Foundation

struct ChannelTopicEventMiddleware: EventMiddleware {
    func handle(event: Event, session: DatabaseSession) -> Event? {
        
        switch event {
        case let event as ChannelTopicCreatedEventDTO:
            do {
                let payload = ChannelPayload(channel: event.channel,
                                             watcherCount: nil,
                                             watchers: nil,
                                             membership: nil,
                                             messages: [],
                                             pinnedMessages: [],
                                             channelReads: [],
                                             isHidden: false,
                                             isPinned: false,
                                             topics: [])
                try session.saveChannel(payload: payload)
            } catch {
                log.error(
                    "Failed to write the `truncatedAt` field update in the database, error: \(error)"
                )
            }
        case let event as ChannelTopicUpdatedEventDTO:
            do {
                _ = try session.saveChannel(payload: event.channel, query: nil, cache: nil)
            } catch {
                log.error(
                    "Failed to write `channel.topic.updated` channel update in the database, error: \(error)"
                )
            }
        case let event as ChannelTopicClosedEventDTO:
            do {
                guard let channelDTO = session.channel(cid: event.cid) else {
                    throw ClientError.ChannelDoesNotExist(cid: event.cid)
                }
                
                channelDTO.isClosedTopic = true
            } catch {
                log.error(
                    "Failed to write the `truncatedAt` field update in the database, error: \(error)"
                )
            }
        case let event as ChannelTopicReopenedEventDTO:
            do {
                guard let channelDTO = session.channel(cid: event.cid) else {
                    throw ClientError.ChannelDoesNotExist(cid: event.cid)
                }
                
                channelDTO.isClosedTopic = false
            } catch {
                log.error(
                    "Failed to write the `truncatedAt` field update in the database, error: \(error)"
                )
            }
        default:
            
            
            break
        }
        
        return event

    }
}
