//
// Copyright 2026 Ermis Inc.
//

import Foundation

/// Controls when invited members are admitted into the MLS ratchet tree for an E2EE channel (`B04`).
///
/// - `welcome`: Invitees are added to the MLS tree at invitation time (KeyPackages consumed, Welcome issued);
///   upon accepting, they can decrypt messages sent from the invitation epoch onward.
/// - `externalJoin`: Invitees are recorded only as `Pending` at invitation time (no peer KeyPackages consumed,
///   no peer Welcome, no epoch bump); upon accepting, they perform `GET /group_info` + `POST /external_join`
///   at the current epoch (Forward Secrecy: decryptable only from acceptance onward).
public enum E2eeInviteJoinMode: String, Codable, Hashable, Sendable {
    case welcome = "welcome"
    case externalJoin = "external_join"

    /// Default invite join mode when omitted on channel creation or absent from a legacy server:
    /// - `messaging` (DM): `.welcome` (preserves DM Message Requests first-message decryptability).
    /// - `team`, gated `topic`, and other group channel types: `.externalJoin`.
    public static func defaultMode(for channelType: ChannelType) -> E2eeInviteJoinMode {
        switch channelType {
        case .messaging:
            return .welcome
        case .team, .topic, .general, .meeting:
            return .externalJoin
        }
    }

    /// Convenience flag representing the UI toggle state (`ON` = `.externalJoin`, `OFF` = `.welcome`).
    public var isExternalJoin: Bool {
        self == .externalJoin
    }
}

/// Centralized policy helpers for B04 invite join mode resolution and Channel Settings UI visibility.
public enum E2eeInviteJoinModePolicy {
    /// Resolves the effective invite join mode for a channel, falling back to the channel-type default.
    public static func effectiveMode(
        explicitMode: E2eeInviteJoinMode?,
        channelType: ChannelType
    ) -> E2eeInviteJoinMode {
        explicitMode ?? E2eeInviteJoinMode.defaultMode(for: channelType)
    }

    /// Determines whether `e2ee_invite_join_mode` may be sent on a channel/topic creation request.
    ///
    /// Sent ONLY when:
    /// - `mlsEnabled == true` (NEVER on plaintext channels),
    /// - NOT a non-gated topic (`!isTopic || gate == true`), AND
    /// - server capability `e2ee_invite_join_mode == true`.
    public static func createRequestInviteJoinMode(
        requestedMode: E2eeInviteJoinMode?,
        channelType: ChannelType,
        mlsEnabled: Bool,
        isTopic: Bool,
        gate: Bool?,
        serverCapabilityEnabled: Bool
    ) -> E2eeInviteJoinMode? {
        guard serverCapabilityEnabled, mlsEnabled else {
            return nil
        }
        if isTopic, gate != true {
            return nil
        }
        return effectiveMode(explicitMode: requestedMode, channelType: channelType)
    }

    /// Strict visibility guard for the Channel Settings invite join mode toggle (`B04`).
    ///
    /// Visible ONLY when ALL of the following hold:
    /// 1. Server capability `e2ee_invite_join_mode` is enabled.
    /// 2. Channel has MLS encryption enabled (`channel.mlsEnabled == true`).
    /// 3. Channel is NOT a non-gated topic (`channel.type != .topic || channel.gate == true`).
    /// 4. Caller is an active (non-banned, non-restricted) `Owner` or `Moder`.
    public static func canManageInviteJoinMode(
        channel: Channel?,
        serverCapabilityEnabled: Bool
    ) -> Bool {
        guard serverCapabilityEnabled, let channel else {
            return false
        }
        return canManageInviteJoinMode(
            mlsEnabled: channel.mlsEnabled,
            channelType: channel.type,
            gate: channel.gate,
            callerRole: (channel.membership ?? (channel.type == .topic ? channel.parent?.membership : nil))?.memberRole,
            isCallerBanned: channel.isCurrentUserBanned,
            isCallerRestricted: channel.isCurrentUserRestricted,
            serverCapabilityEnabled: serverCapabilityEnabled
        )
    }

    /// Pure-value overload of the strict B04 Channel Settings visibility guard for unit testing and UI logic.
    public static func canManageInviteJoinMode(
        mlsEnabled: Bool,
        channelType: ChannelType,
        gate: Bool,
        callerRole: MemberRole?,
        isCallerBanned: Bool = false,
        isCallerRestricted: Bool = false,
        serverCapabilityEnabled: Bool
    ) -> Bool {
        guard serverCapabilityEnabled, mlsEnabled else {
            return false
        }
        if channelType == .topic, !gate {
            return false
        }
        guard !isCallerBanned, !isCallerRestricted, let callerRole else {
            return false
        }
        return callerRole == .owner || callerRole == .moderator
    }
}
