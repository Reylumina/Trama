import Foundation

/// 轻量纯内存 BM25F 多字段检索引擎（零外部依赖、纯值类型）。
///
/// 相比普通 BM25 将所有文本拍平为一串，BM25F 允许对标题、专名等高价值短字段与长正文字段
/// 分别配置字段权重 `weight` 与长度归一化系数 `b`，在词频饱和前先做跨字段加权融合，
/// 并支持查询侧词元权重。
enum BM25FEngine {

    struct FieldSpec: Equatable {
        let name: String
        let weight: Double
        let b: Double

        init(name: String, weight: Double = 1.0, b: Double = 0.75) {
            self.name = name
            self.weight = max(0.0, weight)
            self.b = min(1.0, max(0.0, b))
        }
    }

    struct Document<ID: Hashable> {
        let id: ID
        let fields: [String: [String]]
        /// 可选的轻度时序/位置偏好（0.0...1.0），仅在分值接近时轻微倾向较新条目。
        let recencyBias: Double

        init(id: ID, fields: [String: [String]], recencyBias: Double = 0.0) {
            self.id = id
            self.fields = fields
            self.recencyBias = recencyBias
        }
    }

    struct QueryTerm: Equatable {
        let token: String
        let weight: Double

        init(token: String, weight: Double = 1.0) {
            self.token = token
            self.weight = max(0.0, weight)
        }
    }

    struct ScoredHit<ID: Hashable>: Equatable {
        let id: ID
        let score: Double
    }

    /// 合并带权重的查询词元：同一 token 保留最高权重，避免重复累加。
    static func deduplicateQueryTerms(_ terms: [QueryTerm]) -> [QueryTerm] {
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

    /// 对多字段文档集合执行标准 BM25F 排序：
    /// - 仅对查询词集合内的词元统计 TF/DF，大幅减少临时字典分配；
    /// - 文档侧统一做小写归一化，避免大小写不匹配导致静默漏召回；
    /// - 稀疏字段平均长度仅在非空文档上求平均，防止偶发多词窗口被过度惩罚。
    static func rank<ID: Hashable>(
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

        let safeK1 = max(0.0, k1)
        let docCount = Double(documents.count)
        let queryTokenSet = Set(uniqueQuery.map(\.token))

        var fieldTotalLen: [String: Int] = [:]
        var fieldNonEmptyCount: [String: Int] = [:]
        var globalDF: [String: Int] = [:]
        var matchedDocTFs: [(docIdx: Int, perFieldTF: [String: [String: Int]])] = []

        for (docIdx, doc) in documents.enumerated() {
            var seenInDoc = Set<String>()
            var perFieldTF: [String: [String: Int]] = [:]

            for spec in activeSpecs {
                let tokens = doc.fields[spec.name] ?? []
                guard !tokens.isEmpty else { continue }
                fieldTotalLen[spec.name, default: 0] += tokens.count
                fieldNonEmptyCount[spec.name, default: 0] += 1

                var tf: [String: Int] = [:]
                for raw in tokens {
                    let token = raw.lowercased()
                    guard queryTokenSet.contains(token) else { continue }
                    tf[token, default: 0] += 1
                    seenInDoc.insert(token)
                }
                if !tf.isEmpty {
                    perFieldTF[spec.name] = tf
                }
            }

            if !seenInDoc.isEmpty {
                for token in seenInDoc {
                    globalDF[token, default: 0] += 1
                }
                matchedDocTFs.append((docIdx: docIdx, perFieldTF: perFieldTF))
            }
        }

        guard !matchedDocTFs.isEmpty else { return [] }

        var avgFieldLen: [String: Double] = [:]
        for spec in activeSpecs {
            let total = Double(fieldTotalLen[spec.name, default: 0])
            let denom = Double(max(1, fieldNonEmptyCount[spec.name, default: 0]))
            avgFieldLen[spec.name] = max(1.0, total / denom)
        }

        var scored: [(docIdx: Int, hit: ScoredHit<ID>)] = []
        scored.reserveCapacity(matchedDocTFs.count)

        for entry in matchedDocTFs {
            let doc = documents[entry.docIdx]
            var score = 0.0

            for q in uniqueQuery {
                let df = Double(globalDF[q.token, default: 0])
                guard df > 0 else { continue }

                var pseudoTF = 0.0
                for spec in activeSpecs {
                    guard let fieldTF = entry.perFieldTF[spec.name],
                          let rawFreq = fieldTF[q.token],
                          rawFreq > 0 else { continue }
                    let fieldLen = Double(doc.fields[spec.name]?.count ?? 0)
                    let avgLen = avgFieldLen[spec.name] ?? 1.0
                    let norm = (1.0 - spec.b) + spec.b * (fieldLen / avgLen)
                    pseudoTF += spec.weight * (Double(rawFreq) / max(0.1, norm))
                }
                guard pseudoTF > 0 else { continue }

                let idf = log((docCount - df + 0.5) / (df + 0.5) + 1.0)
                let saturated = (pseudoTF * (safeK1 + 1.0)) / (pseudoTF + safeK1)
                score += q.weight * idf * saturated
            }

            if score >= minScore {
                let finalScore = score + 0.05 * min(1.0, max(0.0, doc.recencyBias))
                scored.append((docIdx: entry.docIdx, hit: ScoredHit(id: doc.id, score: finalScore)))
            }
        }

        return Array(
            scored.sorted { lhs, rhs in
                if lhs.hit.score != rhs.hit.score { return lhs.hit.score > rhs.hit.score }
                return lhs.docIdx < rhs.docIdx
            }
            .prefix(limit)
            .map(\.hit)
        )
    }
}
