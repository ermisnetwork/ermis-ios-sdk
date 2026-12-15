//
// Copyright 2026 Ermis Inc.
//

import Foundation
import UIKit

/// 2-stage progressive expand state for long chat message text bubbles:
/// - `.collapsed` (Stage 0): up to 12 visual lines and 600 Unicode scalar characters.
/// - `.mid` (Stage 1): up to 48 visual lines and 2,500 Unicode scalar characters.
/// - `.full` (Stage 2): full unmodified text.
public enum MessageExpandStage: Int, Equatable, Hashable {
    case collapsed = 0
    case mid = 1
    case full = 2
}

/// Pure, presentation-only progressive collapse helper. Never mutates `ChatMessage.text`.
public enum MessageCollapseHelper {

    public static let stage0MaxLines: Int = 12
    public static let stage0MaxChars: Int = 600
    public static let stage1MaxLines: Int = 48
    public static let stage1MaxChars: Int = 2500

    private static let wordBoundaryBackoffUtf16: Int = 40

    private final class VisualFitCacheEntry: NSObject {
        let cutUtf16: Int
        let visuallyOverflowing: Bool

        init(cutUtf16: Int, visuallyOverflowing: Bool) {
            self.cutUtf16 = cutUtf16
            self.visuallyOverflowing = visuallyOverflowing
        }
    }

    private static let visualFitCache: NSCache<NSString, VisualFitCacheEntry> = {
        let cache = NSCache<NSString, VisualFitCacheEntry>()
        cache.countLimit = 400
        return cache
    }()

    /// Cached synchronous visual line-fit resolver for `MessageContentView` so `UITableView`
    /// measures the exact collapsed cell height on the very first `cellForRowAt` pass
    /// (zero post-layout resize or scroll bounce loop) and scrolling back & forth is O(1).
    public static func resolveVisualFit(
        cacheKey: String?,
        attributedText: NSAttributedString,
        maxCutUtf16: Int,
        inlineSuffix: NSAttributedString,
        maxLines: Int,
        width: CGFloat,
        lineFragmentPadding: CGFloat = 0
    ) -> (cutUtf16: Int, visuallyOverflowing: Bool) {
        if let cacheKey, let cached = visualFitCache.object(forKey: cacheKey as NSString) {
            return (cached.cutUtf16, cached.visuallyOverflowing)
        }

        let safeLen = min(max(0, maxCutUtf16), attributedText.length)
        let probe = NSMutableAttributedString(
            attributedString: attributedText.attributedSubstring(from: NSRange(location: 0, length: safeLen))
        )
        if inlineSuffix.length > 0 {
            probe.append(inlineSuffix)
        }

        let lines = countVisualLines(
            for: probe,
            width: width,
            lineFragmentPadding: lineFragmentPadding
        )
        let result: (Int, Bool)
        if lines > maxLines {
            let bestCut = findMaxPrefixCutFittingLines(
                for: attributedText,
                maxCutUtf16: safeLen,
                inlineSuffix: inlineSuffix,
                maxLines: maxLines,
                width: width,
                lineFragmentPadding: lineFragmentPadding
            )
            result = (bestCut, true)
        } else {
            result = (safeLen, false)
        }

        if let cacheKey {
            visualFitCache.setObject(
                VisualFitCacheEntry(cutUtf16: result.0, visuallyOverflowing: result.1),
                forKey: cacheKey as NSString
            )
        }
        return result
    }

    public struct StageLimits: Equatable {
        public let maxLines: Int
        public let maxChars: Int

        public init(maxLines: Int, maxChars: Int) {
            self.maxLines = maxLines
            self.maxChars = maxChars
        }
    }

    public struct TruncationPlan: Equatable {
        public let cutUtf16Length: Int
        public let truncatedByText: Bool
        public let maxLines: Int

        public init(cutUtf16Length: Int, truncatedByText: Bool, maxLines: Int) {
            self.cutUtf16Length = cutUtf16Length
            self.truncatedByText = truncatedByText
            self.maxLines = maxLines
        }
    }

    public struct CollapseControls: Equatable {
        public let showSeeMore: Bool
        public let showShowLess: Bool
        public let nextStageOnSeeMore: MessageExpandStage

        public init(showSeeMore: Bool, showShowLess: Bool, nextStageOnSeeMore: MessageExpandStage) {
            self.showSeeMore = showSeeMore
            self.showShowLess = showShowLess
            self.nextStageOnSeeMore = nextStageOnSeeMore
        }
    }

    public static func limits(for stage: MessageExpandStage) -> StageLimits? {
        switch stage {
        case .collapsed:
            return StageLimits(maxLines: stage0MaxLines, maxChars: stage0MaxChars)
        case .mid:
            return StageLimits(maxLines: stage1MaxLines, maxChars: stage1MaxChars)
        case .full:
            return nil
        }
    }

    public static func countHardLines(in text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var lines = 1
        for scalar in text.unicodeScalars where scalar.value == 10 {
            lines += 1
        }
        return lines
    }

    /// Computes a UTF-16 cut length respecting both hard newline count and Unicode scalar count,
    /// guaranteed never to split a UTF-16 surrogate pair.
    public static func computeTruncationPlan(
        for text: String,
        stage: MessageExpandStage
    ) -> TruncationPlan {
        let totalUtf16 = text.utf16.count
        guard let limits = limits(for: stage) else {
            return TruncationPlan(cutUtf16Length: totalUtf16, truncatedByText: false, maxLines: 0)
        }
        guard !text.isEmpty else {
            return TruncationPlan(cutUtf16Length: 0, truncatedByText: false, maxLines: limits.maxLines)
        }

        var scalarCount = 0
        var lineCount = 1
        var utf16Offset = 0
        var cutUtf16Offset: Int?
        var cutByChars = false

        for scalar in text.unicodeScalars {
            if scalar.value == 10 {
                if lineCount >= limits.maxLines {
                    cutUtf16Offset = utf16Offset
                    break
                }
                lineCount += 1
            }

            if scalarCount >= limits.maxChars {
                cutUtf16Offset = utf16Offset
                cutByChars = true
                break
            }

            scalarCount += 1
            utf16Offset += scalar.utf16.count
        }

        guard var finalCut = cutUtf16Offset else {
            return TruncationPlan(cutUtf16Length: totalUtf16, truncatedByText: false, maxLines: limits.maxLines)
        }

        let nsText = text as NSString
        if cutByChars && finalCut > 0 {
            let minCut = max(0, finalCut - wordBoundaryBackoffUtf16)
            var j = finalCut
            while j > minCut {
                let codeUnit = nsText.character(at: j - 1)
                if codeUnit == 32 || codeUnit == 10 || codeUnit == 9 {
                    finalCut = j - 1
                    break
                }
                j -= 1
            }
        }

        while finalCut > 0 {
            let codeUnit = nsText.character(at: finalCut - 1)
            if codeUnit == 32 || codeUnit == 9 {
                finalCut -= 1
            } else {
                break
            }
        }

        return TruncationPlan(
            cutUtf16Length: finalCut,
            truncatedByText: true,
            maxLines: limits.maxLines
        )
    }

    public static func truncatePlainText(
        _ text: String,
        stage: MessageExpandStage
    ) -> (text: String, truncatedByText: Bool) {
        let plan = computeTruncationPlan(for: text, stage: stage)
        guard plan.truncatedByText else {
            return (text, false)
        }
        let prefix = (text as NSString).substring(to: plan.cutUtf16Length)
        return ("\(prefix)…", true)
    }

    /// Slices a formatted `NSAttributedString` safely at a Unicode scalar boundary while preserving
    /// Markdown, link, and `@mention` attributes up to the cut point.
    public static func truncateAttributedString(
        _ attributedText: NSAttributedString,
        stage: MessageExpandStage,
        ellipsisAttributes: [NSAttributedString.Key: Any]
    ) -> (attributedText: NSAttributedString, plan: TruncationPlan) {
        let plan = computeTruncationPlan(for: attributedText.string, stage: stage)
        guard plan.truncatedByText else {
            return (attributedText, plan)
        }
        let safeLength = min(plan.cutUtf16Length, attributedText.length)
        let mutable = NSMutableAttributedString(
            attributedString: attributedText.attributedSubstring(
                from: NSRange(location: 0, length: safeLength)
            )
        )
        mutable.append(NSAttributedString(string: "…", attributes: ellipsisAttributes))
        return (mutable, plan)
    }

    /// Measures visual wrapped line count at `width` using an off-screen TextKit 1 layout manager
    /// without mutating a live `UITextView`.
    public static func countVisualLines(
        for attributedText: NSAttributedString,
        width: CGFloat,
        lineFragmentPadding: CGFloat = 0
    ) -> Int {
        guard width > 1, attributedText.length > 0 else { return 0 }
        let textStorage = NSTextStorage(attributedString: attributedText)
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = lineFragmentPadding
        textContainer.maximumNumberOfLines = 0
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: textContainer)

        var lineCount = 0
        var index = 0
        let numberOfGlyphs = layoutManager.numberOfGlyphs
        while index < numberOfGlyphs {
            var lineRange = NSRange(location: 0, length: 0)
            layoutManager.lineFragmentRect(forGlyphAt: index, effectiveRange: &lineRange)
            guard lineRange.length > 0 else { break }
            index = NSMaxRange(lineRange)
            lineCount += 1
        }
        return lineCount
    }

    /// Binary-searches the maximum UTF-16 prefix cut length (guaranteed never to split a UTF-16 surrogate pair)
    /// such that `attributedText[0..<cut] + inlineSuffix` renders in `<= maxLines` visual lines at `width`.
    public static func findMaxPrefixCutFittingLines(
        for attributedText: NSAttributedString,
        maxCutUtf16: Int,
        inlineSuffix: NSAttributedString,
        maxLines: Int,
        width: CGFloat,
        lineFragmentPadding: CGFloat = 0
    ) -> Int {
        guard width > 1, maxLines > 0, attributedText.length > 0 else { return 0 }
        let nsText = attributedText.string as NSString
        var lo = 0
        var hi = min(maxCutUtf16, attributedText.length)
        var best = 0

        while lo <= hi {
            let candidateMid = (lo + hi) >> 1
            var mid = candidateMid
            if mid > 0 && mid < nsText.length {
                let prev = nsText.character(at: mid - 1)
                let curr = nsText.character(at: mid)
                if prev >= 0xD800 && prev <= 0xDBFF && curr >= 0xDC00 && curr <= 0xDFFF {
                    mid -= 1
                }
            }
            var trimmedLen = mid
            while trimmedLen > 0 {
                let ch = nsText.character(at: trimmedLen - 1)
                if ch == 32 || ch == 9 || ch == 10 {
                    trimmedLen -= 1
                } else {
                    break
                }
            }

            let candidate = NSMutableAttributedString(
                attributedString: attributedText.attributedSubstring(
                    from: NSRange(location: 0, length: trimmedLen)
                )
            )
            candidate.append(inlineSuffix)

            let lines = countVisualLines(
                for: candidate,
                width: width,
                lineFragmentPadding: lineFragmentPadding
            )
            if lines <= maxLines {
                if trimmedLen > best { best = trimmedLen }
                lo = candidateMid + 1
            } else {
                hi = candidateMid - 1
            }
        }
        return best
    }

    /// Computes button visibility for the active stage and overflow status:
    /// - `.collapsed` & overflowing: "See more" only (-> `.mid`).
    /// - `.mid` & still overflowing: "See more" (-> `.full`) + "Show less" (-> `.collapsed`).
    /// - `.mid` & fits completely: "Show less" only (no redundant second "See more").
    /// - `.full`: "Show less" only (-> `.collapsed`).
    public static func resolveCollapseControls(
        stage: MessageExpandStage,
        isOverflowingCurrentStage: Bool
    ) -> CollapseControls {
        switch stage {
        case .collapsed:
            return CollapseControls(
                showSeeMore: isOverflowingCurrentStage,
                showShowLess: false,
                nextStageOnSeeMore: .mid
            )
        case .mid:
            return CollapseControls(
                showSeeMore: isOverflowingCurrentStage,
                showShowLess: true,
                nextStageOnSeeMore: .full
            )
        case .full:
            return CollapseControls(
                showSeeMore: false,
                showShowLess: true,
                nextStageOnSeeMore: .full
            )
        }
    }
}
