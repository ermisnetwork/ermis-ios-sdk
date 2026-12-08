import Foundation

/// One application can occur in both the message index and its wrapper-event index.
/// They retain different ordering clocks while identifying the same canonical message.
/// Because Bellboy mutates the live `messages` table in place on edits/reactions/pins while
/// the `e2ee_sync_index` wrapper keeps the immutable creation snapshot, the `messages`-table
/// copy (`outer.created_at == data.created_at`) may carry newer mutable fields (`updated_at`,
/// `last_event_seq`, reaction/pin metadata, and—strictly when `updated_at > created_at`—edited
/// `mls_ciphertext` / attachments / mentions).
enum E2eeScopeEnvelopeIdentity {
    private static let mutableMetadataKeys: Set<String> = [
        "last_event_seq",
        "reaction_counts",
        "latest_reactions",
        "reaction_scores",
        "own_reactions",
        "pinned",
        "pinned_at",
        "pinned_by",
    ]
    private static let mutableEditKeys: Set<String> = [
        "updated_at",
        "mls_ciphertext",
        "e2ee_attachment_ids",
        "attachments",
        "mentioned_users",
        "mentioned_all",
    ]

    static func matches(_ stored: Data, _ incoming: Data) -> Bool {
        if stored == incoming { return true }
        guard case .dictionary(var a) = try? JSONDecoder().decode(RawJSON.self, from: stored),
              case .dictionary(var b) = try? JSONDecoder().decode(RawJSON.self, from: incoming),
              a["type"] == .string("application"), b["type"] == a["type"],
              let eventId = a["event_id"]?.stringValue, UUID(uuidString: eventId) != nil,
              b["event_id"] == a["event_id"],
              case .dictionary(let payload) = a["data"],
              payload["id"] == a["event_id"],
              let messageTime = payload["created_at"]?.stringValue,
              let firstTime = a["created_at"]?.stringValue,
              let secondTime = b["created_at"]?.stringValue,
              firstTime == messageTime || secondTime == messageTime,
              let messageDate = timestamp(messageTime),
              let firstDate = timestamp(firstTime), let secondDate = timestamp(secondTime),
              firstDate >= messageDate, secondDate >= messageDate else { return false }
        // Preserve every payload/routing/identity field, including the message's own clock.
        // Never replace the stored envelope or use this equality as a cursor/protocol proof.
        a.removeValue(forKey: "created_at")
        b.removeValue(forKey: "created_at")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let left = try? encoder.encode(RawJSON.dictionary(a)),
           let right = try? encoder.encode(RawJSON.dictionary(b)),
           left == right {
            return true
        }
        // Only allow in-place Bellboy `messages`-table mutation drift when strictly one copy is
        // the live `messages` row (`outer.created_at == data.created_at`) and the other is the
        // immutable wrapper-index row (`outer.created_at > data.created_at`).
        guard firstDate != secondDate else { return false }
        var live = firstTime == messageTime ? a : b
        var index = firstTime == messageTime ? b : a
        guard case .dictionary(var liveData) = live.removeValue(forKey: "data"),
              case .dictionary(var indexData) = index.removeValue(forKey: "data"),
              let liveRoot = try? encoder.encode(RawJSON.dictionary(live)),
              let indexRoot = try? encoder.encode(RawJSON.dictionary(index)),
              liveRoot == indexRoot else { return false }

        if let liveSeq = nonNegativeInt(liveData["last_event_seq"]),
           let indexSeq = nonNegativeInt(indexData["last_event_seq"]),
           liveSeq < indexSeq {
            return false
        }

        let liveUpdatedDate = liveData["updated_at"]?.stringValue.flatMap(timestamp)
        let indexUpdatedDate = indexData["updated_at"]?.stringValue.flatMap(timestamp)
        let isGenuinePostCreateEdit: Bool = {
            guard let liveUpdatedDate, liveUpdatedDate > messageDate else { return false }
            if let indexUpdatedDate {
                return indexUpdatedDate < liveUpdatedDate
            }
            return true
        }()

        for key in mutableMetadataKeys {
            liveData.removeValue(forKey: key)
            indexData.removeValue(forKey: key)
        }
        if isGenuinePostCreateEdit {
            for key in mutableEditKeys {
                liveData.removeValue(forKey: key)
                indexData.removeValue(forKey: key)
            }
        }
        guard let leftData = try? encoder.encode(RawJSON.dictionary(liveData)),
              let rightData = try? encoder.encode(RawJSON.dictionary(indexData)) else { return false }
        return leftData == rightData
    }

    private static func nonNegativeInt(_ value: RawJSON?) -> UInt64? {
        guard case .number(let number)? = value,
              number.isFinite,
              number >= 0,
              number.rounded(.towardZero) == number else { return nil }
        return UInt64(number)
    }

    private static func timestamp(_ value: String) -> String? {
        guard value.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,9})?Z$", options: .regularExpression) != nil else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = value.contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        guard parser.date(from: value) != nil else { return nil }
        // Date/ISO8601DateFormatter can round submillisecond values. Preserve the full
        // wire precision when rejecting an index clock that predates the message.
        let parts = value.dropLast().split(separator: ".", omittingEmptySubsequences: false)
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        return String(parts[0]) + fraction + String(repeating: "0", count: 9 - fraction.count)
    }
}
