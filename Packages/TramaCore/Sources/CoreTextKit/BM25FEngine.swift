import Foundation

/// 轻量纯内存 BM25F 多字段检索引擎（零外部依赖、纯值类型），提供可复用的预建倒排索引。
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

    /// 单个词项的倒排表：`documentIndices` 按原始文档数组顺序升序排列，
    /// `fieldFrequencies` 与 `documentIndices` 逐项对应并按活跃字段顺序平铺。
    public struct PostingList: Equatable, Sendable {
        public let documentIndices: [Int]
        public let fieldFrequencies: [Int]
        public let fieldCount: Int

        public var count: Int { documentIndices.count }

        init(
            documentIndices: [Int],
            fieldFrequencies: [Int],
            fieldCount: Int
        ) {
            self.documentIndices = documentIndices
            self.fieldFrequencies = fieldFrequencies
            self.fieldCount = fieldCount
        }
    }

    /// 预建倒排索引：一次构建语料级 `docFreq`、各字段平均长度 `avgFieldLength` 与 `postings`，
    /// 检索时仅遍历查询词命中的候选文档，不再全表扫描或重算 `CorpusStats`。
    public struct InvertedIndex<ID: Hashable & Sendable>: Sendable {
        private struct MutablePostingList {
            var documentIndices: [Int] = []
            var fieldFrequencies: [Int] = []
        }

        public let documentIDs: [ID]
        public let documentCount: Int
        public let docFreq: [String: Int]
        public let avgFieldLength: [String: Double]
        public let postings: [String: PostingList]

        private let fieldSpecs: [FieldSpec]
        private let documentFieldLengths: [[Int]]
        private let fieldAverageLengths: [Double]
        private let recencyBiases: [Double]

        public init(
            documents: [Document<ID>],
            fieldSpecs: [FieldSpec]
        ) {
            let activeSpecs = fieldSpecs.filter { $0.weight > 0 }
            let fieldCount = activeSpecs.count

            var lengthsByDocument: [[Int]] = []
            lengthsByDocument.reserveCapacity(documents.count)
            var fieldTokenTotals = [Int](repeating: 0, count: fieldCount)
            var fieldNonEmptyCounts = [Int](repeating: 0, count: fieldCount)
            var buildingDocFreq: [String: Int] = [:]
            var buildingPostings: [String: MutablePostingList] = [:]

            for (docIndex, document) in documents.enumerated() {
                var fieldLengths = [Int](repeating: 0, count: fieldCount)
                var tokenFrequencies: [String: [Int: Int]] = [:]

                for fieldIndex in 0..<fieldCount {
                    let fieldName = activeSpecs[fieldIndex].name
                    let tokens = document.fields[fieldName] ?? []
                    guard !tokens.isEmpty else { continue }

                    fieldLengths[fieldIndex] = tokens.count
                    fieldTokenTotals[fieldIndex] += tokens.count
                    fieldNonEmptyCounts[fieldIndex] += 1

                    var perTokenCounts: [String: Int] = [:]
                    for raw in tokens {
                        perTokenCounts[raw.lowercased(), default: 0] += 1
                    }
                    for (token, count) in perTokenCounts {
                        var perField = tokenFrequencies[token] ?? [:]
                        perField[fieldIndex] = count
                        tokenFrequencies[token] = perField
                    }
                }
                lengthsByDocument.append(fieldLengths)

                for (token, perField) in tokenFrequencies {
                    buildingDocFreq[token, default: 0] += 1
                    var frequencies = [Int](repeating: 0, count: fieldCount)
                    for (fieldIndex, count) in perField {
                        frequencies[fieldIndex] = count
                    }
                    var postingList = buildingPostings[token] ?? MutablePostingList()
                    postingList.documentIndices.append(docIndex)
                    postingList.fieldFrequencies.append(contentsOf: frequencies)
                    buildingPostings[token] = postingList
                }
            }

            var averagesByField: [String: Double] = [:]
            var averageLengths: [Double] = []
            averageLengths.reserveCapacity(fieldCount)
            for fieldIndex in 0..<fieldCount {
                let average = max(
                    1.0,
                    Double(fieldTokenTotals[fieldIndex])
                        / Double(max(1, fieldNonEmptyCounts[fieldIndex]))
                )
                averageLengths.append(average)
                averagesByField[activeSpecs[fieldIndex].name] = average
            }

            self.fieldSpecs = activeSpecs
            self.documentIDs = documents.map(\.id)
            self.documentCount = documents.count
            self.docFreq = buildingDocFreq
            self.avgFieldLength = averagesByField
            self.postings = buildingPostings.mapValues { postingList in
                PostingList(
                    documentIndices: postingList.documentIndices,
                    fieldFrequencies: postingList.fieldFrequencies,
                    fieldCount: fieldCount
                )
            }
            self.documentFieldLengths = lengthsByDocument
            self.fieldAverageLengths = averageLengths
            self.recencyBiases = documents.map(\.recencyBias)
        }

        /// 仅遍历查询词命中的倒排表给候选文档打分；传入 `documentIndexRange` 时在该原始文档子区间内重算统计。
        public func search(
            queryTerms: [QueryTerm],
            k1: Double = 1.5,
            minScore: Double = 0.25,
            limit: Int = 5,
            documentIndexRange: Range<Int>? = nil
        ) -> [ScoredHit<ID>] {
            let fieldCount = fieldSpecs.count
            guard documentCount > 0, fieldCount > 0, limit > 0 else { return [] }
            let uniqueQuery = BM25FEngine.deduplicateQueryTerms(queryTerms)
            guard !uniqueQuery.isEmpty else { return [] }

            let scope: Range<Int>
            if let documentIndexRange {
                let lower = max(0, min(documentIndexRange.lowerBound, documentCount))
                let upper = max(lower, min(documentIndexRange.upperBound, documentCount))
                guard lower < upper else { return [] }
                scope = lower..<upper
            } else {
                scope = 0..<documentCount
            }
            let isScoped = documentIndexRange != nil
            let scopeDocumentCount = scope.count
            let averages: [Double]
            if isScoped {
                var totals = [Int](repeating: 0, count: fieldCount)
                var nonEmpty = [Int](repeating: 0, count: fieldCount)
                for docIndex in scope {
                    let lengths = documentFieldLengths[docIndex]
                    for fieldIndex in 0..<fieldCount where lengths[fieldIndex] > 0 {
                        totals[fieldIndex] += lengths[fieldIndex]
                        nonEmpty[fieldIndex] += 1
                    }
                }
                averages = (0..<fieldCount).map { fieldIndex in
                    max(
                        1.0,
                        Double(totals[fieldIndex]) / Double(max(1, nonEmpty[fieldIndex]))
                    )
                }
            } else {
                averages = fieldAverageLengths
            }

            let safeK1 = max(0.0, k1)
            let docCount = Double(scopeDocumentCount)
            var candidateScores: [Int: Double] = [:]

            for queryTerm in uniqueQuery where queryTerm.weight > 0 {
                guard let postingList = postings[queryTerm.token],
                      postingList.count > 0 else { continue }

                let startOffset: Int
                let endOffset: Int
                if isScoped {
                    startOffset = Self.lowerBound(scope.lowerBound, in: postingList.documentIndices)
                    endOffset = Self.lowerBound(scope.upperBound, in: postingList.documentIndices)
                    guard startOffset < endOffset else { continue }
                } else {
                    startOffset = 0
                    endOffset = postingList.count
                }

                let df = isScoped
                    ? endOffset - startOffset
                    : docFreq[queryTerm.token, default: 0]
                guard df > 0 else { continue }

                let idf = log((docCount - Double(df) + 0.5) / (Double(df) + 0.5) + 1.0)
                let documentIndices = postingList.documentIndices
                let fieldFrequencies = postingList.fieldFrequencies

                for offset in startOffset..<endOffset {
                    let docIndex = documentIndices[offset]
                    let docFieldLengths = documentFieldLengths[docIndex]
                    let base = offset * fieldCount
                    var pseudoTF = 0.0
                    for fieldIndex in 0..<fieldCount {
                        let rawFreq = fieldFrequencies[base + fieldIndex]
                        guard rawFreq > 0 else { continue }
                        let spec = fieldSpecs[fieldIndex]
                        let fieldLength = Double(docFieldLengths[fieldIndex])
                        let norm = (1.0 - spec.b) + spec.b * (fieldLength / averages[fieldIndex])
                        pseudoTF += spec.weight * (Double(rawFreq) / max(0.1, norm))
                    }
                    guard pseudoTF > 0 else { continue }
                    let saturated = (pseudoTF * (safeK1 + 1.0)) / (pseudoTF + safeK1)
                    candidateScores[docIndex, default: 0.0] += queryTerm.weight * idf * saturated
                }
            }

            let scored = candidateScores.compactMap { docIndex, rawScore -> (docIndex: Int, hit: ScoredHit<ID>)? in
                guard rawScore >= minScore else { return nil }
                let bias = 0.05 * min(1.0, max(0.0, recencyBiases[docIndex]))
                return (
                    docIndex: docIndex,
                    hit: ScoredHit(id: documentIDs[docIndex], score: rawScore + bias)
                )
            }

            return scored
                .sorted { lhs, rhs in
                    if lhs.hit.score != rhs.hit.score { return lhs.hit.score > rhs.hit.score }
                    return lhs.docIndex < rhs.docIndex
                }
                .prefix(limit)
                .map(\.hit)
        }

        private static func lowerBound(_ value: Int, in sorted: [Int]) -> Int {
            var low = 0
            var high = sorted.count
            while low < high {
                let mid = low + (high - low) / 2
                if sorted[mid] < value {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return low
        }
    }

    /// 预计算的语料级 BM25F 统计，供增量索引与逐文档打分复用。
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

    /// 对多字段文档集合执行标准 BM25F 排序；重复检索应优先复用 `InvertedIndex`。
    public static func rank<ID: Hashable & Sendable>(
        documents: [Document<ID>],
        fieldSpecs: [FieldSpec],
        queryTerms: [QueryTerm],
        k1: Double = 1.5,
        minScore: Double = 0.25,
        limit: Int = 5
    ) -> [ScoredHit<ID>] {
        guard !documents.isEmpty, !fieldSpecs.isEmpty, limit > 0 else { return [] }
        return InvertedIndex(documents: documents, fieldSpecs: fieldSpecs).search(
            queryTerms: queryTerms,
            k1: k1,
            minScore: minScore,
            limit: limit
        )
    }
}
