import CoreTextKit
import Foundation

/// 中文长文分词与查询归一化，供段落级 BM25F 与工具检索共用。
public enum ManuscriptTokenizer {

    /// 高频虚词、小说泛连接词及常见写作元指令词；元指令词不承载正文检索信号。
    private static let instructionStopTokens: Set<String> = [
        "请", "帮我", "请帮我", "回顾", "前文", "前面", "之前", "参照", "参考", "根据", "总结", "描写",
        "续写", "这段", "刚才", "原文", "片段", "提到", "提及", "看看", "查一下", "上下文", "衔接",
        "接着", "继续写", "相关", "细节", "内容",
    ]

    public static let stopTokens: Set<String> = CJKTokenizerCore.baseStopTokens.union(instructionStopTokens)

    private static let separators = CharacterSet.whitespacesAndNewlines
        .union(.punctuationCharacters)

    /// 查询中的字面短语（按标点与空白切分），用于 BM25F 精确命中加分。
    public static func literalPhrases(in query: String) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var phrases: [String] = []
        var seen: Set<String> = []
        for segment in trimmed.components(separatedBy: separators) {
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

    public static func weightedQueryTerms(for query: String) -> [BM25FEngine.QueryTerm] {
        var terms: [BM25FEngine.QueryTerm] = []
        for token in tokenize(query) where !stopTokens.contains(token.lowercased()) {
            terms.append(BM25FEngine.QueryTerm(token: token, weight: 1.0))
        }
        for phrase in literalPhrases(in: query) {
            terms.append(BM25FEngine.QueryTerm(token: phrase, weight: 1.35))
        }
        return BM25FEngine.deduplicateQueryTerms(terms)
    }

    /// 中文友好分词：简体分词 + 单字碎片 Bigram + 中英/中数混排保留。
    public static func tokenize(_ text: String) -> [String] {
        CJKTokenizerCore.tokenize(text, stopTokens: stopTokens)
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
