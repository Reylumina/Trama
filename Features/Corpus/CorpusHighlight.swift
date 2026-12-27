// 语料搜索结果高亮：将匹配关键词的文本片段标记为强调色。
//
// 在内存中计算匹配区间，列表项统一使用该渲染逻辑，确保搜索结果与高亮显示一致。

import SwiftUI

enum CorpusHighlight {
    /// 将 `text` 中所有匹配 `tokens` 的片段标记为强调色。
    ///
    /// 多个词条重叠时合并区间，避免分段过度离散。
    static func attributed(
        _ text: String,
        tokens: [String],
        accent: Color = Theme.accent,
        accentSoft: Color = Theme.accentSoft
    ) -> AttributedString {
        guard !tokens.isEmpty, !text.isEmpty else { return AttributedString(text) }
        let ranges = matchRanges(in: text, tokens: tokens)
        guard !ranges.isEmpty else { return AttributedString(text) }

        var result = AttributedString(text)
        for range in ranges {
            guard let lower = AttributedString.Index(range.lowerBound, within: result),
                  let upper = AttributedString.Index(range.upperBound, within: result)
            else { continue }
            result[lower..<upper].foregroundColor = accent
            result[lower..<upper].backgroundColor = accentSoft
        }
        return result
    }

    static func containsMatch(_ text: String, tokens: [String]) -> Bool {
        guard !tokens.isEmpty else { return false }
        let lowered = text.lowercased()
        return tokens.contains { lowered.contains($0.lowercased()) }
    }

    private static func matchRanges(in text: String, tokens: [String]) -> [Range<String.Index>] {
        guard !text.isEmpty, !tokens.isEmpty else { return [] }

        var ranges: [Range<String.Index>] = []
        for token in tokens where !token.isEmpty {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let found = text.range(
                      of: token,
                      options: [.caseInsensitive, .diacriticInsensitive],
                      range: searchStart..<text.endIndex
                  ) {
                ranges.append(found)
                searchStart = found.upperBound
            }
        }

        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for range in ranges {
            if let last = merged.last, range.lowerBound < last.upperBound {
                if range.upperBound > last.upperBound {
                    merged[merged.count - 1] = last.lowerBound..<range.upperBound
                }
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
