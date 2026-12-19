//
// Copyright 2026 Ermis Inc.
//

import ErmisShared
import Foundation

/// Classified call-initiation error category from backend `POST /signal` responses.
public enum CallSignalErrorKind: Equatable {
    /// Recipient set `call_privacy = "nobody"` (`"recipient does not accept calls"`).
    case nobody
    /// Recipient set `call_privacy = "contacts_only"` and backend returned explicit contacts-only message.
    case contactsOnly
    /// Backend returned `ermis_code == 9` (`HaveToAcceptInviteFirst`) because caller/callee are not accepted friends.
    case friendshipRequired
    /// Either side blocked the other (`ermis_code == 14` or `"unblock"` message).
    case blocked
    /// Recipient is busy on another call (`ermis_code == 20`).
    case receiverBusy
    /// Caller or recipient is banned in this channel (`ermis_code == 8`).
    case banned
    /// Any other unclassified error.
    case other(String?)

    public var userFacingMessage: String {
        switch self {
        case .nobody:
            return "This user does not accept calls."
        case .contactsOnly:
            return "This user only accepts calls from contacts."
        case .friendshipRequired:
            return "Both users must accept the friend invite before calling."
        case .blocked:
            return "Unblock this user before calling."
        case .receiverBusy:
            return "This user is currently on another call."
        case .banned:
            return "You cannot call this user because you are banned from this channel."
        case .other(let message):
            if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return message
            }
            return "Something went wrong"
        }
    }
}

/// Classifies `POST /signal` errors so `CallPrivacy::Nobody` and `CallPrivacy::ContactsOnly`
/// are never collapsed into the generic friendship-required message.
public enum CallSignalErrorClassifier {
    public static func classify(_ error: Error) -> CallSignalErrorKind {
        if let direct = error as? ErmisChat.ErmisApiError {
            return classify(ermisCode: direct.code, message: direct.message)
        }
        if let shared = error as? ErmisShared.ErmisApiError {
            return classify(ermisCode: shared.code, message: shared.message)
        }
        if let clientError = error as? ClientError {
            if let shared = clientError.ermisApiError {
                return classify(ermisCode: shared.code, message: shared.message)
            }
            if let chatErr = clientError.underlyingError as? ErmisChat.ErmisApiError {
                return classify(ermisCode: chatErr.code, message: chatErr.message)
            }
            if let sharedErr = clientError.underlyingError as? ErmisShared.ErmisApiError {
                return classify(ermisCode: sharedErr.code, message: sharedErr.message)
            }
        }
        return classify(ermisCode: nil, message: error.localizedDescription)
    }

    public static func classify(ermisCode: Int?, message: String?) -> CallSignalErrorKind {
        let normalized = (message ?? "").lowercased()

        // Evaluate explicit privacy strings FIRST so `Nobody` is never misclassified
        // as `friendshipRequired` regardless of error code.
        if normalized.contains("does not accept calls") {
            return .nobody
        }
        if normalized.contains("only accepts calls from contacts") {
            return .contactsOnly
        }

        if let ermisCode {
            switch ErmisErrorType(code: ermisCode) {
            case .needAcceptInvite:
                return .friendshipRequired
            case .needUnblockFirst:
                return .blocked
            case .otherCallInProgress:
                return .receiverBusy
            case .bannedFromChannel:
                return .banned
            default:
                break
            }
        }

        if normalized.contains("unblock") {
            return .blocked
        }
        if normalized.contains("accept invite first") {
            return .friendshipRequired
        }

        return .other(message)
    }
}
