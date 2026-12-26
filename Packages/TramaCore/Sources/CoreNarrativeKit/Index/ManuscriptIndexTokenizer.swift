import CoreTextKit
import Foundation

extension ManuscriptIndex {

    // MARK: - 中文分词、领域专名保护与查询词归一化

    /// 中文高频单字与常见小说双字停用词，降低虚词对 BM25F 长度归一化与打分的污染。
    public static let stopTokens: Set<String> = CJKTokenizerCore.baseStopTokens

    /// 将领域专名词典预处理为小写且按长度降序的稳定列表，避免在每个句窗内重复排序。
    public static func sortedDomainTerms(_ domainTerms: Set<String>) -> [String] {
        guard !domainTerms.isEmpty else { return [] }
        return Array(
            Set(
                domainTerms
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { $0.count >= 2 }
            )
        ).sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }
    }

    /// 统计文本中命中的领域专名（按最长匹配不重叠计真实频次），防止「青云宗」与「青云」子串重叠虚计。
    public static func extractDomainTermMatches(in text: String, domainTerms: Set<String>) -> [String] {
        extractDomainTermMatches(in: text, sortedTerms: sortedDomainTerms(domainTerms))
    }

    public static func extractDomainTermMatches(in text: String, sortedTerms: [String]) -> [String] {
        guard !text.isEmpty, !sortedTerms.isEmpty else { return [] }
        let lowerText = text.lowercased()
        var occupied: [Range<String.Index>] = []
        var matches: [String] = []

        for term in sortedTerms {
            var searchStart = lowerText.startIndex
            while searchStart < lowerText.endIndex,
                  let range = lowerText.range(of: term, range: searchStart..<lowerText.endIndex) {
                let overlaps = occupied.contains { $0.lowerBound < range.upperBound && range.lowerBound < $0.upperBound }
                if !overlaps {
                    occupied.append(range)
                    matches.append(term)
                }
                searchStart = range.upperBound
            }
        }
        return matches
    }

    /// 中文友好分词（`NLTokenizer(.word)` + 简体语言锁定 + 领域专名真实频次 + 碎片单字 Bigram + 中数混排保留）：
    /// 构造双字段 BM25F 文档时，`body` 字段传 `includeDomainMatches: false` 以避免与 `entities` 字段双重计分。
    public static func tokenize(
        _ text: String,
        domainTerms: Set<String> = [],
        includeDomainMatches: Bool = true
    ) -> [String] {
        guard !text.isEmpty else { return [] }
        let leading = includeDomainMatches
            ? extractDomainTermMatches(in: text, domainTerms: domainTerms)
            : []
        return CJKTokenizerCore.tokenize(text, stopTokens: stopTokens, leadingTokens: leading)
    }

    public static func fallbackBigramTokens(_ text: String) -> [String] {
        CJKTokenizerCore.fallbackBigramTokens(text, stopTokens: stopTokens)
    }

    public static func containsCJK(_ text: String) -> Bool {
        CJKTokenizerCore.containsCJK(text)
    }

    public static func isCJK(_ ch: Character) -> Bool {
        CJKTokenizerCore.isCJK(ch)
    }
}
