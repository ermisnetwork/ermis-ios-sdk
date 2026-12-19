import Foundation
import XCTest
#if !E2EE_ENVELOPE_IDENTITY_STANDALONE
@testable import ErmisChat
#endif

final class E2eeScopeEnvelopeIdentityTests: XCTestCase {
    private let messageTime = "2026-11-05T04:22:14.251311Z"
    private let eventTime = "2026-11-05T04:22:14.251325Z"
    private let uuid = "ac73b0ed-1111-4111-8111-111111111111"

    private func envelope(time: String? = nil, kind: String = "application", payload: [String: RawJSON] = [:], root: [String: RawJSON] = [:]) throws -> Data {
        var data: [String: RawJSON] = ["id": .string(uuid), "created_at": .string(messageTime), "mls_ciphertext": "AAEC", "mls_epoch": 66, "cid": "team:project:group", "user": ["id": "sender"], "aad": "bound"]
        data.merge(payload) { _, new in new }
        var object: [String: RawJSON] = ["event_id": .string(uuid), "created_at": .string(time ?? messageTime), "type": .string(kind), "data": .dictionary(data)]
        object.merge(root) { _, new in new }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(RawJSON.dictionary(object))
    }

    func testExactEnvelopeRemainsIdempotent() throws {
        let value = try envelope()
        XCTAssertTrue(E2eeScopeEnvelopeIdentity.matches(value, value))
    }

    func testRealDualIndexMicrosecondDifferenceMatchesInBothOrders() throws {
        let message = try envelope()
        let wrapper = try envelope(time: eventTime)
        XCTAssertNotEqual(message, wrapper)
        XCTAssertTrue(E2eeScopeEnvelopeIdentity.matches(message, wrapper))
        XCTAssertTrue(E2eeScopeEnvelopeIdentity.matches(wrapper, message))
    }

    func testNonApplicationTypesRetainStrictClockIdentity() throws {
        for kind in ["protocol", "metadata", "future_event"] {
            XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(try envelope(kind: kind), try envelope(time: eventTime, kind: kind)))
        }
    }

    func testCiphertextAndAllBindingFieldsRemainImmutable() throws {
        let mutations: [[String: RawJSON]] = [
            ["mls_ciphertext": "AAED"], ["mls_epoch": 67], ["aad": "different"],
            ["cid": "team:project:other"], ["user": ["id": "other"]],
            ["id": "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"],
            ["created_at": .string(eventTime)], ["future_payload": true]
        ]
        for mutation in mutations {
            XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(try envelope(), try envelope(time: eventTime, payload: mutation)))
        }
    }

    func testRootIdentityRoutingAndUnknownFieldsRemainImmutable() throws {
        for mutation: [String: RawJSON] in [["event_id": "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"], ["cid": "other"], ["future_field": true]] {
            XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(try envelope(), try envelope(time: eventTime, root: mutation)))
        }
    }

    func testBothOuterClocksDetachedFromMessageAreRejected() throws {
        XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(try envelope(time: eventTime), try envelope(time: "2026-11-05T04:22:14.251326Z")))
    }

    func testClockOneMicrosecondBeforeMessageIsRejected() throws {
        XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(try envelope(), try envelope(time: "2026-11-05T04:22:14.251310Z")))
    }

    func testNanosecondOrderingIsNotRoundedByDate() throws {
        let inner: [String: RawJSON] = ["created_at": "2026-11-05T04:22:14.251311123Z"]
        let message = try envelope(time: "2026-11-05T04:22:14.251311123Z", payload: inner)
        XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(message, try envelope(time: "2026-11-05T04:22:14.251311122Z", payload: inner)))
        XCTAssertTrue(E2eeScopeEnvelopeIdentity.matches(message, try envelope(time: "2026-11-05T04:22:14.251311124Z", payload: inner)))
    }

    func testVariablePrecisionUTCClocksCompareExactly() throws {
        let inner: [String: RawJSON] = ["created_at": "2026-11-05T04:22:14Z"]
        XCTAssertTrue(E2eeScopeEnvelopeIdentity.matches(try envelope(time: "2026-11-05T04:22:14Z", payload: inner), try envelope(time: "2026-11-05T04:22:14.000001Z", payload: inner)))
    }

    func testInvalidAndNonUTCClocksAreRejected() throws {
        for time in ["invalid", "2026-11-05T04:22:14.251325+00:00", "2026-11-05T04:22:14.2513250000Z"] {
            XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(try envelope(), try envelope(time: time)))
        }
    }

    func testNonUUIDAndUnboundMessageIdsAreRejected() throws {
        let root: [String: RawJSON] = ["event_id": "not-a-uuid"]
        let payload: [String: RawJSON] = ["id": "not-a-uuid"]
        XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(try envelope(payload: payload, root: root), try envelope(time: eventTime, payload: payload, root: root)))
        XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(try envelope(payload: ["id": "other"]), try envelope(time: eventTime, payload: ["id": "other"])))
    }

    func testEditedLiveMessageMatchesImmutableWrapperIndexCopyInBothOrders() throws {
        // Reproduces BUG-IOS-DUAL-INDEX-EDITED-MESSAGE-DUPLICATE-01:
        // Bellboy mutates the `messages`-table row in place on edit (`updated_at > created_at`,
        // `last_event_seq` bumped, new `mls_ciphertext`) while the 5us-later `e2ee_sync_index`
        // wrapper keeps the immutable original creation snapshot.
        let liveEdited = try envelope(
            time: messageTime,
            payload: [
                "mls_ciphertext": "EDITED_CIPHERTEXT_354B",
                "updated_at": "2026-11-05T04:22:15.100000Z",
                "last_event_seq": 502,
            ]
        )
        let indexOriginal = try envelope(
            time: eventTime,
            payload: [
                "mls_ciphertext": "ORIGINAL_CIPHERTEXT_244B",
                "last_event_seq": 501,
            ]
        )
        XCTAssertTrue(E2eeScopeEnvelopeIdentity.matches(liveEdited, indexOriginal))
        XCTAssertTrue(E2eeScopeEnvelopeIdentity.matches(indexOriginal, liveEdited))

        // Immutable fields (epoch, user, cid, aad, unknown fields) must still fail closed even when edited!
        let tamperedEpoch = try envelope(
            time: messageTime,
            payload: [
                "mls_ciphertext": "EDITED_CIPHERTEXT_354B",
                "updated_at": "2026-11-05T04:22:15.100000Z",
                "mls_epoch": 67,
            ]
        )
        XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(tamperedEpoch, indexOriginal))

        // Reversed last_event_seq (live older than creation index) must still fail closed.
        let regressedSeq = try envelope(
            time: messageTime,
            payload: [
                "mls_ciphertext": "EDITED_CIPHERTEXT_354B",
                "updated_at": "2026-11-05T04:22:15.100000Z",
                "last_event_seq": 500,
            ]
        )
        XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(regressedSeq, indexOriginal))
    }

    func testReactionMetadataDriftOnLiveMessageMatchesImmutableWrapperIndexCopy() throws {
        let liveReacted = try envelope(
            time: messageTime,
            payload: [
                "last_event_seq": 505,
                "reaction_counts": ["like": 1],
            ]
        )
        let indexOriginal = try envelope(
            time: eventTime,
            payload: [
                "last_event_seq": 504,
            ]
        )
        XCTAssertTrue(E2eeScopeEnvelopeIdentity.matches(liveReacted, indexOriginal))
        XCTAssertTrue(E2eeScopeEnvelopeIdentity.matches(indexOriginal, liveReacted))

        // Ciphertext drift WITHOUT `updated_at > created_at` must STILL be rejected!
        let uneditedCipherMismatch = try envelope(
            time: messageTime,
            payload: [
                "mls_ciphertext": "TAMPERED",
                "last_event_seq": 505,
            ]
        )
        XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(uneditedCipherMismatch, indexOriginal))
    }

    func testGatedTopicRealtimeProtocolMatchesScopeSyncParentCidInBothOrders() throws {
        // Reproduces P0-3: WebSocket `SendEvent::protocol` on gated topics omits root `parent_cid`,
        // while `/v1/e2ee/scope_sync` emits `"parent_cid": "<team_cid>"` from `e2ee_sync_index`.
        let wsProtocol = try envelope(
            time: messageTime,
            kind: "protocol",
            payload: ["epoch": 1, "group_generation": 0, "type": "welcome", "welcome": "AAEC"],
            root: ["cid": "topic:proj:gated-topic"]
        )
        let wsProtocolNullParent = try envelope(
            time: messageTime,
            kind: "protocol",
            payload: ["epoch": 1, "group_generation": 0, "type": "welcome", "welcome": "AAEC"],
            root: ["cid": "topic:proj:gated-topic", "parent_cid": .`nil`]
        )
        let scopeSyncProtocol = try envelope(
            time: messageTime,
            kind: "protocol",
            payload: ["epoch": 1, "group_generation": 0, "type": "welcome", "welcome": "AAEC"],
            root: ["cid": "topic:proj:gated-topic", "parent_cid": "team:proj:parent-team"]
        )

        XCTAssertTrue(E2eeScopeEnvelopeIdentity.matches(wsProtocol, scopeSyncProtocol))
        XCTAssertTrue(E2eeScopeEnvelopeIdentity.matches(scopeSyncProtocol, wsProtocol))
        XCTAssertTrue(E2eeScopeEnvelopeIdentity.matches(wsProtocolNullParent, scopeSyncProtocol))
        XCTAssertTrue(E2eeScopeEnvelopeIdentity.matches(scopeSyncProtocol, wsProtocolNullParent))
    }

    func testProtocolConflictingParentCidClockOrPayloadRemainsRejected() throws {
        let baseWS = try envelope(
            time: messageTime,
            kind: "protocol",
            payload: ["epoch": 1, "group_generation": 0, "type": "welcome", "welcome": "AAEC"],
            root: ["cid": "topic:proj:gated-topic"]
        )
        let parentA = try envelope(
            time: messageTime,
            kind: "protocol",
            payload: ["epoch": 1, "group_generation": 0, "type": "welcome", "welcome": "AAEC"],
            root: ["cid": "topic:proj:gated-topic", "parent_cid": "team:proj:parent-a"]
        )
        let parentB = try envelope(
            time: messageTime,
            kind: "protocol",
            payload: ["epoch": 1, "group_generation": 0, "type": "welcome", "welcome": "AAEC"],
            root: ["cid": "topic:proj:gated-topic", "parent_cid": "team:proj:parent-b"]
        )
        let differentClock = try envelope(
            time: eventTime,
            kind: "protocol",
            payload: ["epoch": 1, "group_generation": 0, "type": "welcome", "welcome": "AAEC"],
            root: ["cid": "topic:proj:gated-topic", "parent_cid": "team:proj:parent-a"]
        )
        let tamperedPayload = try envelope(
            time: messageTime,
            kind: "protocol",
            payload: ["epoch": 2, "group_generation": 0, "type": "welcome", "welcome": "AAEC"],
            root: ["cid": "topic:proj:gated-topic", "parent_cid": "team:proj:parent-a"]
        )
        let selfParent = try envelope(
            time: messageTime,
            kind: "protocol",
            payload: ["epoch": 1, "group_generation": 0, "type": "welcome", "welcome": "AAEC"],
            root: ["cid": "topic:proj:gated-topic", "parent_cid": "topic:proj:gated-topic"]
        )
        let malformedParent = try envelope(
            time: messageTime,
            kind: "protocol",
            payload: ["epoch": 1, "group_generation": 0, "type": "welcome", "welcome": "AAEC"],
            root: ["cid": "topic:proj:gated-topic", "parent_cid": 123]
        )

        XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(parentA, parentB))
        XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(baseWS, differentClock))
        XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(baseWS, tamperedPayload))
        XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(baseWS, selfParent))
        XCTAssertFalse(E2eeScopeEnvelopeIdentity.matches(baseWS, malformedParent))
    }
}
