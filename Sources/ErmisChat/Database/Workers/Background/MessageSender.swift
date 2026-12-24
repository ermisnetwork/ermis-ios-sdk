//
// Copyright 2025 Ermis Inc.
//

import CoreData
import Foundation
import ErmisShared

/// Observers the storage for messages pending send and sends them.
///
/// Sending of the message has the following phases:
///     1. When a message with `.pending` state local state appears in the db, the sender eques it in the sending queue for the
///     channel the message belongs to.
///     2. The pending messages are send one by one order by their `locallyCreatedAt` value ascending.
///     3. When the message is being sent, its local state is changed to `.sending`
///     4. If the operation is successful, the local state of the message is changed to `nil`. If the operation fails, the local
///     state of is changed to `sendingFailed`.
///
// TODO:
/// - Message send retry
/// - Start sending messages when connection status changes (offline -> online)
///
class MessageSender: Worker {
    /// Because we need to be sure messages for every channel are sent in the correct order, we create a sending queue for
    /// every cid. These queues can send messages in parallel.
    @Atomic private var sendingQueueByCid: [ChannelId: MessageSendingQueue] = [:]

    private lazy var observer = ListDatabaseObserver<MessageDTO, MessageDTO>(
        context: self.database.backgroundReadOnlyContext,
        fetchRequest: MessageDTO
            .messagesPendingSendFetchRequest(),
        itemCreator: { $0 }
    )

    private let sendingDispatchQueue: DispatchQueue = .init(
        label: "network.ermis.ErmisClient.MessageSenderQueue",
        qos: .userInitiated,
        attributes: [.concurrent]
    )

    let messageRepository: MessageRepository
    let eventsNotificationCenter: EventNotificationCenter
    private let internetConnection: InternetConnection?
    private var connectionStatusObserver: EventObserver?

    init(
        messageRepository: MessageRepository,
        eventsNotificationCenter: EventNotificationCenter,
        database: DatabaseContainer,
        apiClient: APIClient,
        internetConnection: InternetConnection? = nil
    ) {
        self.messageRepository = messageRepository
        self.eventsNotificationCenter = eventsNotificationCenter
        self.internetConnection = internetConnection
        super.init(database: database, apiClient: apiClient)
        // Wake FIFO-held offline `.sealed` successors as soon as an earlier dispatched intent settles.
        messageRepository.onOutgoingIntentSettled = { [weak self] _ in
            self?.rescueOfflineSendingMessages()
        }
        // We need to initialize the observer synchronously
        _ = observer

        connectionStatusObserver = EventObserver(
            notificationCenter: eventsNotificationCenter,
            transform: { $0 as? ConnectionStatusUpdated },
            callback: { [weak self] event in
                guard event.connectionStatus == .connected else { return }
                self?.rescueOfflineSendingMessages()
            }
        )

        internetConnection?.notificationCenter.addObserver(
            self,
            selector: #selector(internetConnectionAvailabilityDidChange(_:)),
            name: .internetConnectionAvailabilityDidChange,
            object: internetConnection
        )

        // The rest can be done on a background queue
        sendingDispatchQueue.async { [weak self] in
            self?.observer.onChange = { self?.handleChanges(changes: $0) }
            do {
                try self?.observer.startObserving()

                // Send the existing unsent message first. We can simulate callback from the observer and ignore
                // the index path completely.
                if let changes = self?.observer.items.map({ ListChange.insert($0, index: .init(item: 0, section: 0)) }) {
                    self?.handleChanges(changes: changes)
                }
                self?.database.write {
                    $0.rescueMessagesStuckInSending()
                }
            } catch {
                log.error("Failed to start MessageSender worker. \(error)")
            }
        }
    }

    deinit {
        internetConnection?.notificationCenter.removeObserver(
            self,
            name: .internetConnectionAvailabilityDidChange,
            object: internetConnection
        )
    }

    @objc private func internetConnectionAvailabilityDidChange(_ notification: Notification) {
        guard notification.internetConnectionStatus?.isAvailable == true else { return }
        rescueOfflineSendingMessages()
    }

    func rescueOfflineSendingMessages() {
        sendingDispatchQueue.async { [weak self] in
            guard let self else { return }
            self.database.write { session in
                let inFlightIds: Set<MessageId> = Set(
                    self.sendingQueueByCid.values.flatMap { $0.inFlightMessageIds }
                )
                session.rescueMessagesStuckInSending(excludingMessageIds: inFlightIds)
            }
        }
    }

    /// Re-fetches pending outgoing messages persisted from another process (e.g. Share Extension)
    /// into the shared App Group Core Data store while the main app was already alive.
    func refreshCrossProcessPendingMessages() {
        sendingDispatchQueue.async { [weak self] in
            guard let self else { return }
            self.database.backgroundReadOnlyContext.perform { [weak self] in
                guard let self else { return }
                self.database.backgroundReadOnlyContext.refreshAllObjects()
                do {
                    try self.observer.startObserving()
                    let changes = self.observer.items.map {
                        ListChange.insert($0, index: .init(item: 0, section: 0))
                    }
                    if !changes.isEmpty {
                        self.handleChanges(changes: changes)
                    }
                } catch {
                    log.error("Failed to refresh cross-process MessageSender queue. \(error)")
                }
            }
        }
    }

    func handleChanges(changes: [ListChange<MessageDTO>]) {
        // Convert changes to a dictionary of requests by their cid
        var newRequests: [ChannelId: [MessageSendingQueue.SendRequest]] = [:]
        changes.forEach { change in
            switch change {
            case .insert(let dto, index: _), .update(let dto, index: _):
                database.backgroundReadOnlyContext.performAndWait {
                    guard let cid = dto.channel.map({ try? ChannelId(cid: $0.cid) }) else {
                        log.error("Skipping sending of the message \(dto.id) because the channel info is missing.")
                        return
                    }
                    // Create the array if it didn't exist
                    guard let cid = cid else { return }
                    newRequests[cid] = newRequests[cid] ?? []
                    newRequests[cid]!.append(.init(
                        messageId: dto.id,
                        createdLocallyAt: (dto.locallyCreatedAt ?? dto.createdAt).bridgeDate
                    ))
                }
            case .move, .remove:
                break
            }
        }

        // If there are requests, add them to proper queues
        guard !newRequests.isEmpty else { return }

        _sendingQueueByCid.mutate { sendingQueueByCid in
            newRequests.forEach { cid, requests in
                if sendingQueueByCid[cid] == nil {
                    sendingQueueByCid[cid] = MessageSendingQueue(
                        messageRepository: self.messageRepository,
                        eventsNotificationCenter: self.eventsNotificationCenter,
                        dispatchQueue: sendingDispatchQueue
                    )
                }

                sendingQueueByCid[cid]?.scheduleSend(requests: requests)
            }
        }
    }
}

/// This objects takes care of sending messages to the server in the order they have been enqueued.
private class MessageSendingQueue {
    let messageRepository: MessageRepository
    let eventsNotificationCenter: EventNotificationCenter
    let dispatchQueue: DispatchQueue

    init(
        messageRepository: MessageRepository,
        eventsNotificationCenter: EventNotificationCenter,
        dispatchQueue: DispatchQueue
    ) {
        self.messageRepository = messageRepository
        self.eventsNotificationCenter = eventsNotificationCenter
        self.dispatchQueue = dispatchQueue
    }

    /// We use Set because the message Id is the main identifier. Thanks to this, it's possible to schedule message for sending
    /// multiple times without having to worry about that.
    @Atomic private(set) var requests: Set<SendRequest> = []

    var inFlightMessageIds: Set<MessageId> {
        Set(requests.map(\.messageId))
    }

    /// Schedules sending of the message. All already scheduled messages with `createdLocallyAt` older than these ones will
    /// be sent first.
    func scheduleSend(requests: [SendRequest]) {
        var wasEmpty: Bool = false
        _requests.mutate { mutableRequests in
            wasEmpty = mutableRequests.isEmpty
            mutableRequests.formUnion(requests)
        }

        if wasEmpty {
            sendNextMessage()
        }
    }

    /// Gets the oldest message from the queue and tries to send it.
    private func sendNextMessage() {
        dispatchQueue.async { [weak self] in
            // Sort the messages and send the oldest one
            // If this proves to be a bottleneck in the future, we might
            // switch to using a custom `OrderedSet`
            guard let request = self?.requests.sorted(by: { $0.createdLocallyAt < $1.createdLocallyAt }).first else { return }

            self?.messageRepository.sendMessage(with: request.messageId) { [weak self] result in
                self?.removeRequestAndContinue(request)
                if let error = result.error {
                    switch error {
                    case .messageDoesNotExist,
                         .messageNotPendingSend,
                         .messageDoesNotHaveValidChannel:
                        let event = NewMessageErrorEvent(messageId: request.messageId, error: error)
                        self?.eventsNotificationCenter.process(event)
                    case let .failedToSendMessage(error), let .failedToEncryptedMessage(error):
                        let event = NewMessageErrorEvent(messageId: request.messageId, error: error)
                        self?.eventsNotificationCenter.process(event)
                    }
                }
            }
        }
    }

    private func removeRequestAndContinue(_ request: SendRequest) {
        _requests.mutate { $0.remove(request) }
        sendNextMessage()
    }
}

extension MessageSendingQueue {
    struct SendRequest: Hashable {
        let messageId: MessageId
        let createdLocallyAt: Date

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.messageId == rhs.messageId
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(messageId)
        }
    }
}
