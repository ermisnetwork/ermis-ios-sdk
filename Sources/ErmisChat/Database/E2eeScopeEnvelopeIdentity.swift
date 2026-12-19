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
              case .dictionary(var b) = try? JSONDecoder().decode(RawJSON.self, from: incoming) else { return false }
        if a["type"] == .string("protocol"), b["type"] == .string("protocol") {
            return matchesProtocolWithOptionalParentCid(a, b)
        }
        guard a["type"] == .string("application"), b["type"] == a["type"],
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

    /// Realtime WebSocket `SendEvent::protocol` on gated topics historically omitted root `parent_cid`,
    /// whereas HTTP `/v1/e2ee/scope_sync` populates `parent_cid` from `e2ee_sync_index`.
    /// Allow matching strictly when ONLY root `parent_cid` is absent/null on one side and a valid
    /// parent channel CID string on the other, while every other root & payload field (including
    /// `event_id`, `cid`, `created_at`, `data.*`, and `acceptance_context`) is byte-for-byte identical.
    private static func matchesProtocolWithOptionalParentCid(
        _ left: [String: RawJSON],
        _ right: [String: RawJSON]
    ) -> Bool {
        guard let eventId = left["event_id"]?.stringValue, UUID(uuidString: eventId) != nil,
              right["event_id"] == left["event_id"],
              let cid = left["cid"]?.stringValue, !cid.isEmpty,
              right["cid"] == left["cid"],
              let leftCreatedAt = left["created_at"]?.stringValue, !leftCreatedAt.isEmpty,
              right["created_at"] == left["created_at"] else {
            return false
        }
        guard let leftParent = normalizedOptionalParentCid(left["parent_cid"]),
              let rightParent = normalizedOptionalParentCid(right["parent_cid"]) else {
            return false
        }
        let parentCid: String
        switch (leftParent, rightParent) {
        case (nil, let value?), (let value?, nil):
            parentCid = value
        default:
            return false
        }
        guard parentCid != cid,
              let colon = parentCid.firstIndex(of: ":"),
              colon != parentCid.startIndex,
              parentCid.index(after: colon) != parentCid.endIndex else {
            return false
        }
        var strippedLeft = left
        var strippedRight = right
        strippedLeft.removeValue(forKey: "parent_cid")
        strippedRight.removeValue(forKey: "parent_cid")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encodedLeft = try? encoder.encode(RawJSON.dictionary(strippedLeft)),
              let encodedRight = try? encoder.encode(RawJSON.dictionary(strippedRight)) else {
            return false
        }
        return encodedLeft == encodedRight
    }

    /// Returns `.some(nil)` for absent or JSON `null`, `.some(string)` for a string value,
    /// or `nil` for malformed non-string types (fail-closed).
    private static func normalizedOptionalParentCid(_ value: RawJSON?) -> String?? {
        guard let value else { return .some(nil) }
        switch value {
        case .`nil`:
            return .some(nil)
        case .string(let cid):
            return .some(cid)
        default:
            return nil
        }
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
