import Foundation

/// 供 `CoreRecallKit` 与 `CoreNarrativeKit` 共用的检索、采样与输出截断纯函数。
public enum TextSearch {
    private static let phraseSeparators = CharacterSet.whitespacesAndNewlines
        .union(.punctuationCharacters)

    /// 按序列进度分桶均衡抽样，保留首尾代表样本。
    public static func stratifiedSample<T>(_ items: [T], limit: Int) -> [T] {
        guard limit > 0, items.count > limit else { return items }
        return (0..<limit).map { bucket in
            let start = bucket * items.count / limit
            let end = (bucket + 1) * items.count / limit
            let sample: Int
            if limit == 1 {
                sample = items.count / 2
            } else if bucket == 0 {
                sample = start
            } else if bucket == limit - 1 {
                sample = end - 1
            } else {
                sample = (start + end) / 2
            }
            return items[min(items.count - 1, max(0, sample))]
        }
    }

    /// 按整行边界截断超长工具输出，尽量保持输出行完整。
    public static func boundedOutput(
        _ text: String,
        maxChars: Int,
        lineNotice: String = "\n…（结果已按完整行截断）",
        hardNotice: String = "\n…（结果已截断）"
    ) -> String {
        guard text.count > maxChars else { return text }
        let limit = max(0, maxChars - lineNotice.count)
        let prefix = String(text.prefix(limit))
        if let lineBreak = prefix.range(of: "\n", options: .backwards),
           prefix.distance(from: prefix.startIndex, to: lineBreak.lowerBound) >= limit / 2 {
            return String(prefix[..<lineBreak.lowerBound]) + lineNotice
        }
        return String(text.prefix(max(0, maxChars - hardNotice.count))) + hardNotice
    }

    /// 按空白与标点提取查询中的去重字面短语（按长度降序，过滤停用词）。
    public static func literalPhrases(
        in query: String,
        stopTokens: Set<String> = CJKTokenizerCore.baseStopTokens
    ) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var phrases: [String] = []
        var seen: Set<String> = []
        for segment in trimmed.components(separatedBy: phraseSeparators) {
            let clean = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 2 else { continue }
            let key = clean.lowercased()
            guard !stopTokens.contains(key), seen.insert(key).inserted else { continue }
            phrases.append(clean)
        }
        return phrases.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0 < $1
        }
    }

    /// 构造带权重的 BM25F 查询词元列表（字面短语权重高于普通分词）。
    public static func weightedQueryTerms(
        for query: String,
        stopTokens: Set<String> = CJKTokenizerCore.baseStopTokens,
        tokenWeight: Double = 1.0,
        phraseWeight: Double = 1.35
    ) -> [BM25FEngine.QueryTerm] {
        var terms: [BM25FEngine.QueryTerm] = []
        for token in CJKTokenizerCore.tokenize(query, stopTokens: stopTokens)
            where !stopTokens.contains(token.lowercased()) {
            terms.append(BM25FEngine.QueryTerm(token: token, weight: tokenWeight))
        }
        for phrase in literalPhrases(in: query, stopTokens: stopTokens) {
            terms.append(BM25FEngine.QueryTerm(token: phrase, weight: phraseWeight))
        }
        return BM25FEngine.deduplicateQueryTerms(terms)
    }
}
