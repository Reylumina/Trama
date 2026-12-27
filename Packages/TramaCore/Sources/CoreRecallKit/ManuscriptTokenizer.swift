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

    /// 查询中的字面短语（按标点与空白切分），用于 BM25F 精确命中加分。
    public static func literalPhrases(in query: String) -> [String] {
        TextSearch.literalPhrases(in: query, stopTokens: stopTokens)
    }

    public static func weightedQueryTerms(for query: String) -> [BM25FEngine.QueryTerm] {
        TextSearch.weightedQueryTerms(for: query, stopTokens: stopTokens)
    }
}
