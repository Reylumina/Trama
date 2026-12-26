import Foundation

/// 中文旁白去 AI 味密度检查的每千字阈值基线（严格豁免对白引号内部文字）。
public struct StyleLintThresholds: Codable, Hashable, Sendable {
    public var hollowPronounsPer1K: Double = 4.0
    public var demonstrativeClutterPer1K: Double = 6.0
    public var contrastiveNegationPer1K: Double = 1.5
    public var narrationEmDashPer1K: Double = 3.0
    /// MUSE App. F 跨句式族替代检测：抑制表面词汇后若裸代词高频连续出现也会暴露 AI 味。
    public var barePronounChainPer1K: Double = 4.5
    public var minimumNarrationChars: Int = 40

    public static let literaryP90 = StyleLintThresholds()
    public static let webFictionP90 = StyleLintThresholds(
        hollowPronounsPer1K: 5.5,
        demonstrativeClutterPer1K: 8.0,
        contrastiveNegationPer1K: 2.2,
        narrationEmDashPer1K: 4.5,
        barePronounChainPer1K: 6.0,
        minimumNarrationChars: 40
    )

    public init(
        hollowPronounsPer1K: Double = 4.0,
        demonstrativeClutterPer1K: Double = 6.0,
        contrastiveNegationPer1K: Double = 1.5,
        narrationEmDashPer1K: Double = 3.0,
        barePronounChainPer1K: Double = 4.5,
        minimumNarrationChars: Int = 40
    ) {
        self.hollowPronounsPer1K = hollowPronounsPer1K
        self.demonstrativeClutterPer1K = demonstrativeClutterPer1K
        self.contrastiveNegationPer1K = contrastiveNegationPer1K
        self.narrationEmDashPer1K = narrationEmDashPer1K
        self.barePronounChainPer1K = barePronounChainPer1K
        self.minimumNarrationChars = minimumNarrationChars
    }
}

/// 按文风语域切换体检基线（对应 MUSE App. F：文学与网文的基线密度应分离）。
public enum StyleLintProfile: String, CaseIterable, Identifiable, Sendable {
    case literary
    case webFiction

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .literary: "文学 / 正剧"
        case .webFiction: "网文 / 快节奏"
        }
    }

    public var thresholds: StyleLintThresholds {
        switch self {
        case .literary: .literaryP90
        case .webFiction: .webFictionP90
        }
    }
}

/// 纯本地确定性中文文风检查器：不发起模型调用，按旁白密度定位模板化句式，
/// 自动跳过双引号、直角引号与双直角引号包裹的人物对白。
public enum ProseStyleLinter {

    private struct RuleSpec {
        let key: String
        let regex: Regex<Substring>
        let threshold: KeyPath<StyleLintThresholds, Double>
    }

    private static let newlineUnit = unichar(Unicode.Scalar("\n").value)
    private static let quotePairs: [unichar: unichar] = [
        unichar(Unicode.Scalar("“").value): unichar(Unicode.Scalar("”").value),
        unichar(Unicode.Scalar("「").value): unichar(Unicode.Scalar("」").value),
        unichar(Unicode.Scalar("『").value): unichar(Unicode.Scalar("』").value),
        unichar(Unicode.Scalar("\"").value): unichar(Unicode.Scalar("\"").value),
    ]

    private static var rules: [RuleSpec] {
        [
            RuleSpec(
                key: "hollow_pronouns",
                regex: #/某种程度|某种|一种难以|一丝|一抹|仿佛某种|不由得|不禁|莫名地/#,
                threshold: \.hollowPronounsPer1K
            ),
            RuleSpec(
                key: "demonstrative_clutter",
                regex: #/这个|那个|这些|那些|这一刻|那一刻|这种|那种/#,
                threshold: \.demonstrativeClutterPer1K
            ),
            RuleSpec(
                key: "contrastive_negation",
                regex: #/(?:不是|并非)[^。！？\n]{1,28}(?:而是|却只是)|与其说[^。！？\n]{1,20}不如说/#,
                threshold: \.contrastiveNegationPer1K
            ),
            RuleSpec(
                key: "narration_em_dash",
                regex: #/——/#,
                threshold: \.narrationEmDashPer1K
            ),
            RuleSpec(
                key: "bare_pronoun_chain",
                regex: #/(?:^|[。！？\n])[他她它][^。！？\n]{0,18}[，,][^。！？\n]{0,12}[他她它]/#,
                threshold: \.barePronounChainPer1K
            ),
        ]
    }

    /// 提取严格位于对话引号之外的连续 UTF-16 旁白区间；遇到换行符时重置未闭合引号以防误吞后文。
    public static func narrationRanges(in text: String) -> [NSRange] {
        let nsText = text as NSString
        let length = nsText.length
        guard length > 0 else { return [] }

        var ranges: [NSRange] = []
        var expectedClosers: [unichar] = []
        var segmentStart: Int? = 0

        for idx in 0..<length {
            let ch = nsText.character(at: idx)
            if ch == newlineUnit {
                expectedClosers.removeAll(keepingCapacity: true)
                if segmentStart == nil {
                    segmentStart = idx
                }
                continue
            }

            if let top = expectedClosers.last, ch == top {
                expectedClosers.removeLast()
                if expectedClosers.isEmpty {
                    segmentStart = idx + 1
                }
                continue
            }

            if let closer = quotePairs[ch] {
                if expectedClosers.isEmpty, let start = segmentStart, idx > start {
                    ranges.append(NSRange(location: start, length: idx - start))
                }
                segmentStart = nil
                expectedClosers.append(closer)
            } else if expectedClosers.isEmpty, segmentStart == nil {
                segmentStart = idx
            }
        }

        if expectedClosers.isEmpty, let start = segmentStart, length > start {
            ranges.append(NSRange(location: start, length: length - start))
        }
        return ranges
    }

    public static func lint(
        _ text: String,
        pageIndex: Int = 0,
        baseUTF16Offset: Int = 0,
        thresholds: StyleLintThresholds = .literaryP90,
        now: Date = Date()
    ) -> StyleLintReport {
        let nsText = text as NSString
        let nRanges = narrationRanges(in: text)

        var narrationCharCount = 0
        for range in nRanges {
            let slice = nsText.substring(with: range)
            narrationCharCount += slice.unicodeScalars.filter {
                !CharacterSet.whitespacesAndNewlines.contains($0)
            }.count
        }

        var metricsPer1K: [String: Double] = [:]
        var collectedSpans: [TextSpanAnchor] = []
        var seenSpanKeys = Set<String>()

        for rule in rules {
            let matchedRanges = nRanges.flatMap {
                matchRanges(of: rule.regex, in: text, narrationRange: $0)
            }
            let per1K = narrationCharCount > 0
                ? Double(matchedRanges.count) * 1_000.0 / Double(narrationCharCount)
                : 0.0
            metricsPer1K[rule.key] = per1K

            guard narrationCharCount >= thresholds.minimumNarrationChars,
                  per1K > thresholds[keyPath: rule.threshold] else {
                continue
            }
            appendFlaggedSpans(
                matchedRanges,
                nsText: nsText,
                pageIndex: pageIndex,
                baseUTF16Offset: baseUTF16Offset,
                seenKeys: &seenSpanKeys,
                into: &collectedSpans
            )
        }

        let sortedSpans = collectedSpans.sorted { lhs, rhs in
            if lhs.utf16Start != rhs.utf16Start { return lhs.utf16Start < rhs.utf16Start }
            return lhs.utf16Length < rhs.utf16Length
        }

        return StyleLintReport(
            metricsPer1KChars: metricsPer1K,
            flaggedSpans: Array(sortedSpans.prefix(maxFlaggedSpans)),
            checkedAt: now
        )
    }

    private static let maxFlaggedSpans = 50
    private static let spanContextRadiusUTF16 = 16

    private static func matchRanges(
        of regex: Regex<Substring>,
        in text: String,
        narrationRange: NSRange
    ) -> [NSRange] {
        guard let stringRange = Range(narrationRange, in: text) else { return [] }
        let slice = String(text[stringRange])
        return slice.matches(of: regex).compactMap { match in
            let localRange = NSRange(match.range, in: slice)
            guard localRange.length > 0 else { return nil }
            return NSRange(
                location: narrationRange.location + localRange.location,
                length: localRange.length
            )
        }
    }

    private static func appendFlaggedSpans(
        _ ranges: [NSRange],
        nsText: NSString,
        pageIndex: Int,
        baseUTF16Offset: Int,
        seenKeys: inout Set<String>,
        into collected: inout [TextSpanAnchor]
    ) {
        for mRange in ranges {
            let key = "\(mRange.location):\(mRange.length)"
            guard seenKeys.insert(key).inserted else { continue }
            let quote = nsText.substring(with: mRange)
            let ctxStart = max(0, mRange.location - spanContextRadiusUTF16)
            let ctxEnd = min(nsText.length, mRange.location + mRange.length + spanContextRadiusUTF16)
            let context = nsText.substring(
                with: NSRange(location: ctxStart, length: max(0, ctxEnd - ctxStart))
            )
            collected.append(
                TextSpanAnchor.make(
                    pageIndex: pageIndex,
                    utf16Start: baseUTF16Offset + mRange.location,
                    utf16Length: mRange.length,
                    quote: quote,
                    paragraphText: context
                )
            )
        }
    }
}

/// 静态中文文风密度检查报告：记录每千字频次指标与标红原文片段。
public struct StyleLintReport: Codable, Hashable, Sendable {
    public var metricsPer1KChars: [String: Double]
    public var flaggedSpans: [TextSpanAnchor]
    public var checkedAt: Date

    public init(
        metricsPer1KChars: [String: Double] = [:],
        flaggedSpans: [TextSpanAnchor] = [],
        checkedAt: Date = Date()
    ) {
        self.metricsPer1KChars = metricsPer1KChars
        self.flaggedSpans = flaggedSpans
        self.checkedAt = checkedAt
    }
}
