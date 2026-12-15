//
// Copyright 2026 Ermis Inc.
//

import XCTest
@testable import ErmisChatUI

final class MessageCollapseTests: XCTestCase {

    func testConstantsMatchOption2ProgressiveThresholds() {
        XCTAssertEqual(MessageCollapseHelper.stage0MaxLines, 12)
        XCTAssertEqual(MessageCollapseHelper.stage0MaxChars, 600)
        XCTAssertEqual(MessageCollapseHelper.stage1MaxLines, 48)
        XCTAssertEqual(MessageCollapseHelper.stage1MaxChars, 2500)
    }

    func testShortMessagesUnder12LinesAnd600CharsAreNotTruncated() {
        let twelveLines = (1...12).map { "Line \($0)" }.joined(separator: "\n")
        let resLines = MessageCollapseHelper.truncatePlainText(twelveLines, stage: .collapsed)
        XCTAssertFalse(resLines.truncatedByText)
        XCTAssertEqual(resLines.text, twelveLines)

        let chars600 = String(repeating: "a", count: 600)
        let resChars = MessageCollapseHelper.truncatePlainText(chars600, stage: .collapsed)
        XCTAssertFalse(resChars.truncatedByText)
        XCTAssertEqual(resChars.text, chars600)

        let controls = MessageCollapseHelper.resolveCollapseControls(stage: .collapsed, isOverflowingCurrentStage: false)
        XCTAssertFalse(controls.showSeeMore)
        XCTAssertFalse(controls.showShowLess)
    }

    func test13LinesOr601CharsTriggersStage0Truncation() {
        let thirteenLines = (1...13).map { "Line \($0)" }.joined(separator: "\n")
        let res13 = MessageCollapseHelper.truncatePlainText(thirteenLines, stage: .collapsed)
        XCTAssertTrue(res13.truncatedByText)
        XCTAssertEqual(MessageCollapseHelper.countHardLines(in: res13.text), 12)
        XCTAssertTrue(res13.text.hasSuffix("…"))

        let chars601 = String(repeating: "x", count: 601)
        let res601 = MessageCollapseHelper.truncatePlainText(chars601, stage: .collapsed)
        XCTAssertTrue(res601.truncatedByText)
        XCTAssertEqual(res601.text.unicodeScalars.count, 601) // 600 + ellipsis
        XCTAssertTrue(res601.text.hasSuffix("…"))
    }

    func testEmojiSurrogateSafetyCountsUnicodeScalarsWithoutSplitting() {
        let emoji600 = String(repeating: "😀", count: 600)
        XCTAssertEqual(emoji600.utf16.count, 1200)
        XCTAssertEqual(emoji600.unicodeScalars.count, 600)
        XCTAssertFalse(MessageCollapseHelper.computeTruncationPlan(for: emoji600, stage: .collapsed).truncatedByText)

        let emoji601 = String(repeating: "😀", count: 601)
        let attributed = NSAttributedString(
            string: emoji601,
            attributes: [.foregroundColor: UIColor.label]
        )
        let result = MessageCollapseHelper.truncateAttributedString(
            attributed,
            stage: .collapsed,
            ellipsisAttributes: [.foregroundColor: UIColor.label]
        )
        XCTAssertTrue(result.plan.truncatedByText)
        XCTAssertEqual(result.attributedText.string, "\(emoji600)…")
    }

    func testMediumMessageFitsInStage1WithShowLessOnly() {
        let medium = (1...25).map { "Row \($0): " + String(repeating: "m", count: 45) }.joined(separator: "\n")
        XCTAssertTrue(MessageCollapseHelper.computeTruncationPlan(for: medium, stage: .collapsed).truncatedByText)
        XCTAssertFalse(MessageCollapseHelper.computeTruncationPlan(for: medium, stage: .mid).truncatedByText)

        let controls = MessageCollapseHelper.resolveCollapseControls(stage: .mid, isOverflowingCurrentStage: false)
        XCTAssertFalse(controls.showSeeMore)
        XCTAssertTrue(controls.showShowLess)
    }

    func test10000CharMessageProgressesStage0ToStage1ToFullCleanly() {
        let tenK = String(repeating: "z", count: 10_000)

        let p0 = MessageCollapseHelper.computeTruncationPlan(for: tenK, stage: .collapsed)
        XCTAssertTrue(p0.truncatedByText)
        XCTAssertEqual(p0.cutUtf16Length, 600)
        let c0 = MessageCollapseHelper.resolveCollapseControls(stage: .collapsed, isOverflowingCurrentStage: true)
        XCTAssertTrue(c0.showSeeMore)
        XCTAssertFalse(c0.showShowLess)
        XCTAssertEqual(c0.nextStageOnSeeMore, .mid)

        let p1 = MessageCollapseHelper.computeTruncationPlan(for: tenK, stage: .mid)
        XCTAssertTrue(p1.truncatedByText)
        XCTAssertEqual(p1.cutUtf16Length, 2500)
        let c1 = MessageCollapseHelper.resolveCollapseControls(stage: .mid, isOverflowingCurrentStage: true)
        XCTAssertTrue(c1.showSeeMore)
        XCTAssertTrue(c1.showShowLess)
        XCTAssertEqual(c1.nextStageOnSeeMore, .full)

        let p2 = MessageCollapseHelper.computeTruncationPlan(for: tenK, stage: .full)
        XCTAssertFalse(p2.truncatedByText)
        XCTAssertEqual(p2.cutUtf16Length, 10_000)
        let c2 = MessageCollapseHelper.resolveCollapseControls(stage: .full, isOverflowingCurrentStage: false)
        XCTAssertFalse(c2.showSeeMore)
        XCTAssertTrue(c2.showShowLess)
    }

    func testAttributedTruncationPreservesLinksAndBackoffsWordBoundary() {
        let linkURL = URL(string: "https://ermis.network")!
        let prefix = "Check https://ermis.network " + String(repeating: "word ", count: 112)
        let full = "\(prefix)https://example.com/very-long-url-segment-here"
        let mutable = NSMutableAttributedString(string: full)
        let firstLinkRange = (full as NSString).range(of: "https://ermis.network")
        mutable.addAttribute(.link, value: linkURL, range: firstLinkRange)

        let result = MessageCollapseHelper.truncateAttributedString(
            mutable,
            stage: .collapsed,
            ellipsisAttributes: [:]
        )
        XCTAssertTrue(result.plan.truncatedByText)
        XCTAssertFalse(result.attributedText.string.contains("https://example.com/very"))
        XCTAssertTrue(result.attributedText.string.hasSuffix("word…"))
        let preservedLink = result.attributedText.attribute(.link, at: firstLinkRange.location, effectiveRange: nil) as? URL
        XCTAssertEqual(preservedLink, linkURL)
    }

    func testSynchronousVisualFitCapsEmoji600To12LinesAtPhoneWidthAndCachesResult() {
        let font = UIFont.systemFont(ofSize: 16)
        let emoji600 = String(repeating: "😀", count: 600)
        let fullAttr = NSAttributedString(string: emoji600, attributes: [.font: font])
        let suffix = NSAttributedString(string: "...\u{00A0}Xem\u{00A0}thêm", attributes: [.font: font])
        let phoneBubbleWidth: CGFloat = 240

        let fit1 = MessageCollapseHelper.resolveVisualFit(
            cacheKey: "unit-test-emoji600-240",
            attributedText: fullAttr,
            maxCutUtf16: fullAttr.length,
            inlineSuffix: suffix,
            maxLines: MessageCollapseHelper.stage0MaxLines,
            width: phoneBubbleWidth
        )
        XCTAssertTrue(fit1.visuallyOverflowing)
        XCTAssertLessThan(fit1.cutUtf16, fullAttr.length)

        let built = NSMutableAttributedString(
            attributedString: fullAttr.attributedSubstring(from: NSRange(location: 0, length: fit1.cutUtf16))
        )
        built.append(suffix)
        let renderedLines = MessageCollapseHelper.countVisualLines(for: built, width: phoneBubbleWidth)
        XCTAssertLessThanOrEqual(renderedLines, MessageCollapseHelper.stage0MaxLines)

        // Second lookup hits NSCache with identical cut
        let fit2 = MessageCollapseHelper.resolveVisualFit(
            cacheKey: "unit-test-emoji600-240",
            attributedText: fullAttr,
            maxCutUtf16: fullAttr.length,
            inlineSuffix: suffix,
            maxLines: MessageCollapseHelper.stage0MaxLines,
            width: phoneBubbleWidth
        )
        XCTAssertEqual(fit1.cutUtf16, fit2.cutUtf16)
        XCTAssertEqual(fit1.visuallyOverflowing, fit2.visuallyOverflowing)
    }
}
