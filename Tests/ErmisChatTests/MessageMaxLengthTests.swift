//
// Copyright 2025 Ermis Inc.
//

import XCTest
@testable import ErmisChat

final class MessageMaxLengthTests: XCTestCase {
    func testDefaultMaxMessageLengthIs10000AcrossConfigAndChannelConfig() {
        XCTAssertEqual(ErmisClientConfig.defaultMaxMessageLength, 10_000)
        XCTAssertEqual(ChannelConfig().maxMessageLength, 10_000)

        let clientConfig = ErmisClientConfig(
            apiKeyString: "fixture",
            endpointEnviroment: EndpointEnviroment(baseURL: URL(string: "https://example.invalid")!)
        )
        XCTAssertEqual(clientConfig.maxMessageLength, 10_000)

        XCTAssertEqual(ErmisClientConfig.resolveMaxMessageLength(channelLimit: nil, clientLimit: nil), 10_000)
        XCTAssertEqual(ErmisClientConfig.resolveMaxMessageLength(channelLimit: 0, clientLimit: 10_000), 10_000)
        XCTAssertEqual(ErmisClientConfig.resolveMaxMessageLength(channelLimit: -1, clientLimit: 0), 10_000)
        XCTAssertEqual(ErmisClientConfig.resolveMaxMessageLength(channelLimit: 12_000, clientLimit: 10_000), 12_000)
        XCTAssertEqual(ErmisClientConfig.resolveMaxMessageLength(channelLimit: nil, clientLimit: 8_000), 8_000)
    }

    func testMessageCharacterCountMatchesUnicodeScalarCount() {
        XCTAssertEqual(ErmisClientConfig.messageCharacterCount(String(repeating: "a", count: 5_000)), 5_000)
        XCTAssertEqual(ErmisClientConfig.messageCharacterCount(String(repeating: "a", count: 10_000)), 10_000)
        XCTAssertEqual(ErmisClientConfig.messageCharacterCount(String(repeating: "a", count: 10_001)), 10_001)

        // Single-scalar emoji repeated 10,000 times must count as 10,000 (matching Rust chars().count()).
        let emoji10k = String(repeating: "\u{1F600}", count: 10_000)
        XCTAssertEqual(ErmisClientConfig.messageCharacterCount(emoji10k), 10_000)
        XCTAssertEqual(ErmisClientConfig.messageCharacterCount(emoji10k + "\u{1F600}"), 10_001)
    }
}
