//
// Copyright 2025 Ermis Inc.
//

import Foundation
import ErmisShared

class NotificationExtensionLifecycle {
    /// How frequently the connected main app refreshes its App Group WebSocket heartbeat.
    static let heartbeatInterval: TimeInterval = 15.0
    /// Maximum heartbeat age before NSE considers the main app dead (force-quit / jetsam-killed).
    /// Must exceed both `heartbeatInterval` (15s) and `WebSocketPingController.pingTimeInterval` (25s).
    static let heartbeatTTL: TimeInterval = 35.0

    private lazy var userDefaults = appGroupIdentifier.flatMap(UserDefaults.init(suiteName:))
    private let isReceivingEventsKey = "ermis.extension.is-receiving-events"
    private let heartbeatTimestampKey = "ermis.extension.ws-heartbeat-at"
    private let appGroupIdentifier: String?
    internal var nowProvider: () -> Date = { Date() }

    init(appGroupIdentifier: String?) {
        self.appGroupIdentifier = appGroupIdentifier
    }

    var isAppReceivingWebSocketEvents: Bool {
        guard let userDefaults = userDefaults else {
            logMissingAppGroupIfNeeded()
            return false
        }
        let lastHeartbeat = userDefaults.double(forKey: heartbeatTimestampKey)
        guard lastHeartbeat > 0 else {
            return false
        }
        let age = nowProvider().timeIntervalSince1970 - lastHeartbeat
        return age >= -5 && age <= Self.heartbeatTTL
    }

    func setAppState(isReceivingEvents: Bool) {
        guard let userDefaults = userDefaults else { return }
        if isReceivingEvents {
            userDefaults.set(nowProvider().timeIntervalSince1970, forKey: heartbeatTimestampKey)
            userDefaults.set(true, forKey: isReceivingEventsKey)
        } else {
            userDefaults.removeObject(forKey: heartbeatTimestampKey)
            userDefaults.set(false, forKey: isReceivingEventsKey)
        }
    }

    func refreshHeartbeat() {
        guard let userDefaults = userDefaults else { return }
        userDefaults.set(nowProvider().timeIntervalSince1970, forKey: heartbeatTimestampKey)
    }

    private func logMissingAppGroupIfNeeded() {
        let isExtension = Bundle.main.bundleURL.pathExtension == "appex"
        guard isExtension else { return }
        log.debug("Unable to share data between the host app and the extension. App Groups is not set up, or has incorrect values")
    }
}
