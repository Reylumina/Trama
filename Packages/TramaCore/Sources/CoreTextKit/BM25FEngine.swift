import Foundation

/// 轻量纯内存 BM25F 多字段检索引擎（零外部依赖、纯值类型）。
public enum BM25FEngine {

    public struct FieldSpec: Equatable, Sendable {
        public let name: String
        public let weight: Double
        public let b: Double

        public init(name: String, weight: Double = 1.0, b: Double = 0.75) {
            self.name = name
            self.weight = max(0.0, weight)
            self.b = min(1.0, max(0.0, b))
        }
    }

    public struct Document<ID: Hashable & Sendable>: Sendable {
        public let id: ID
        public let fields: [String: [String]]
        public let recencyBias: Double

        public init(id: ID, fields: [String: [String]], recencyBias: Double = 0.0) {
            self.id = id
            self.fields = fields
            self.recencyBias = recencyBias
        }
    }

    public struct QueryTerm: Equatable, Sendable {
        public let token: String
        public let weight: Double

        public init(token: String, weight: Double = 1.0) {
            self.token = token
            self.weight = max(0.0, weight)
        }
    }

    public struct ScoredHit<ID: Hashable & Sendable>: Equatable, Sendable {
        public let id: ID
        public let score: Double

        public init(id: ID, score: Double) {
            self.id = id
            self.score = score
        }
    }

    private struct DocumentMatch {
        let fieldLengths: [String: Int]
        let perFieldTF: [String: [String: Int]]
        let matchedTokens: Set<String>
    }

    private struct MatchedDocument {
        let docIndex: Int
        let fieldLengths: [String: Int]
        let perFieldTF: [String: [String: Int]]
        let matchedTokens: Set<String>
    }

    private struct CorpusAnalysis {
        let stats: CorpusStats
        let matches: [MatchedDocument]
    }

    /// 预计算的语料级 BM25F 统计，供批量排序与增量索引共用同一套打分公式。
    public struct CorpusStats: Equatable, Sendable {
        public let documentCount: Int
        public let documentFrequencies: [String: Int]
        public let averageFieldLengths: [String: Double]

        public init(
            documentCount: Int,
            fieldTokenTotals: [String: Int],
            fieldNonEmptyCounts: [String: Int],
            documentFrequencies: [String: Int],
            fieldSpecs: [FieldSpec]
        ) {
            var averages: [String: Double] = [:]
            for spec in fieldSpecs where spec.weight > 0 {
                let total = Double(fieldTokenTotals[spec.name, default: 0])
                let denom = Double(max(1, fieldNonEmptyCounts[spec.name, default: 0]))
                averages[spec.name] = max(1.0, total / denom)
            }
            self.documentCount = max(0, documentCount)
            self.documentFrequencies = documentFrequencies
            self.averageFieldLengths = averages
        }
    }

    /// 合并带权重的查询词元：同一 token 保留最高权重，避免重复累加。
    public static func deduplicateQueryTerms(_ terms: [QueryTerm]) -> [QueryTerm] {
        var maxWeights: [String: Double] = [:]
        var order: [String] = []
        for item in terms {
            let key = item.token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty, item.weight > 0 else { continue }
            if let existing = maxWeights[key] {
                if item.weight > existing {
                    maxWeights[key] = item.weight
                }
            } else {
                maxWeights[key] = item.weight
                order.append(key)
            }
        }
        return order.compactMap { key in
            guard let weight = maxWeights[key] else { return nil }
            return QueryTerm(token: key, weight: weight)
        }
    }

    /// 按预分词字段对单文档打分。
    public static func score(
        termFrequencies: [String: [String: Int]],
        fieldLengths: [String: Int],
        queryTerms: [QueryTerm],
        stats: CorpusStats,
        fieldSpecs: [FieldSpec],
        k1: Double = 1.5,
        minScore: Double = 0.0,
        recencyBias: Double = 0.0
    ) -> Double? {
        guard stats.documentCount > 0, !queryTerms.isEmpty else { return nil }
        let activeSpecs = fieldSpecs.filter { $0.weight > 0 }
        guard !activeSpecs.isEmpty else { return nil }

        let safeK1 = max(0.0, k1)
        let docCount = Double(stats.documentCount)
        var score = 0.0

        for q in queryTerms where q.weight > 0 {
            let df = Double(stats.documentFrequencies[q.token, default: 0])
            guard df > 0 else { continue }

            var pseudoTF = 0.0
            for spec in activeSpecs {
                guard let rawFreq = termFrequencies[spec.name]?[q.token], rawFreq > 0 else { continue }
                let fieldLen = Double(fieldLengths[spec.name, default: 0])
                let avgLen = stats.averageFieldLengths[spec.name] ?? 1.0
                let norm = (1.0 - spec.b) + spec.b * (fieldLen / avgLen)
                pseudoTF += spec.weight * (Double(rawFreq) / max(0.1, norm))
            }
            guard pseudoTF > 0 else { continue }

            let idf = log((docCount - df + 0.5) / (df + 0.5) + 1.0)
            let saturated = (pseudoTF * (safeK1 + 1.0)) / (pseudoTF + safeK1)
            score += q.weight * idf * saturated
        }

        guard score >= minScore else { return nil }
        return score + 0.05 * min(1.0, max(0.0, recencyBias))
    }

    /// 对多字段文档集合执行标准 BM25F 排序。
    public static func rank<ID: Hashable & Sendable>(
        documents: [Document<ID>],
        fieldSpecs: [FieldSpec],
        queryTerms: [QueryTerm],
        k1: Double = 1.5,
        minScore: Double = 0.25,
        limit: Int = 5
    ) -> [ScoredHit<ID>] {
        guard !documents.isEmpty, !fieldSpecs.isEmpty, limit > 0 else { return [] }
        let uniqueQuery = deduplicateQueryTerms(queryTerms)
        guard !uniqueQuery.isEmpty else { return [] }

        let activeSpecs = fieldSpecs.filter { $0.weight > 0 }
        guard !activeSpecs.isEmpty else { return [] }

        let queryTokenSet = Set(uniqueQuery.map(\.token))
        guard let analysis = analyzeCorpus(
            documents: documents,
            specs: activeSpecs,
            queryTokenSet: queryTokenSet
        ) else { return [] }

        let scored = scoreMatches(
            analysis.matches,
            documents: documents,
            stats: analysis.stats,
            specs: activeSpecs,
            queryTerms: uniqueQuery,
            k1: k1,
            minScore: minScore
        )

        return Array(
            scored.sorted { lhs, rhs in
                if lhs.hit.score != rhs.hit.score { return lhs.hit.score > rhs.hit.score }
                return lhs.docIdx < rhs.docIdx
            }
            .prefix(limit)
            .map(\.hit)
        )
    }

    private static func analyzeCorpus<ID: Hashable & Sendable>(
        documents: [Document<ID>],
        specs: [FieldSpec],
        queryTokenSet: Set<String>
    ) -> CorpusAnalysis? {
        var fieldTotalLen: [String: Int] = [:]
        var fieldNonEmptyCount: [String: Int] = [:]
        var globalDF: [String: Int] = [:]
        var matches: [MatchedDocument] = []

        for (docIdx, doc) in documents.enumerated() {
            let match = matchDocument(doc, specs: specs, queryTokenSet: queryTokenSet)
            for (field, length) in match.fieldLengths {
                fieldTotalLen[field, default: 0] += length
                fieldNonEmptyCount[field, default: 0] += 1
            }
            guard !match.matchedTokens.isEmpty else { continue }
            for token in match.matchedTokens {
                globalDF[token, default: 0] += 1
            }
            matches.append(MatchedDocument(
                docIndex: docIdx,
                fieldLengths: match.fieldLengths,
                perFieldTF: match.perFieldTF,
                matchedTokens: match.matchedTokens
            ))
        }
        guard !matches.isEmpty else { return nil }

        let stats = CorpusStats(
            documentCount: documents.count,
            fieldTokenTotals: fieldTotalLen,
            fieldNonEmptyCounts: fieldNonEmptyCount,
            documentFrequencies: globalDF,
            fieldSpecs: specs
        )
        return CorpusAnalysis(stats: stats, matches: matches)
    }

    private static func matchDocument<ID: Hashable & Sendable>(
        _ doc: Document<ID>,
        specs: [FieldSpec],
        queryTokenSet: Set<String>
    ) -> DocumentMatch {
        var fieldLengths: [String: Int] = [:]
        var perFieldTF: [String: [String: Int]] = [:]
        var matchedTokens = Set<String>()
        for spec in specs {
            let tokens = doc.fields[spec.name] ?? []
            guard !tokens.isEmpty else { continue }
            fieldLengths[spec.name] = tokens.count
            let tf = termFrequencies(in: tokens, queryTokenSet: queryTokenSet)
            guard !tf.isEmpty else { continue }
            perFieldTF[spec.name] = tf
            matchedTokens.formUnion(tf.keys)
        }
        return DocumentMatch(
            fieldLengths: fieldLengths,
            perFieldTF: perFieldTF,
            matchedTokens: matchedTokens
        )
    }

    private static func termFrequencies(
        in tokens: [String],
        queryTokenSet: Set<String>
    ) -> [String: Int] {
        var tf: [String: Int] = [:]
        for raw in tokens {
            let token = raw.lowercased()
            guard queryTokenSet.contains(token) else { continue }
            tf[token, default: 0] += 1
        }
        return tf
    }

    private static func scoreMatches<ID: Hashable & Sendable>(
        _ matches: [MatchedDocument],
        documents: [Document<ID>],
        stats: CorpusStats,
        specs: [FieldSpec],
        queryTerms: [QueryTerm],
        k1: Double,
        minScore: Double
    ) -> [(docIdx: Int, hit: ScoredHit<ID>)] {
        matches.compactMap { match -> (docIdx: Int, hit: ScoredHit<ID>)? in
            let doc = documents[match.docIndex]
            guard let finalScore = score(
                termFrequencies: match.perFieldTF,
                fieldLengths: match.fieldLengths,
                queryTerms: queryTerms,
                stats: stats,
                fieldSpecs: specs,
                k1: k1,
                minScore: minScore,
                recencyBias: doc.recencyBias
            ) else { return nil }
            return (
                docIdx: match.docIndex,
                hit: ScoredHit(id: doc.id, score: finalScore)
            )
        }
    }
}
