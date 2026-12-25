import Foundation

extension ContextOrchestrator {

    /// 单轮直出模式下的结构化多字段 BM25F 预检：
    /// 在不依赖模型 Tool Calling 的前提下，按当前指令与尾段正文一次性捞出高相关的离场实体档案与历史事件/伏笔，
    /// 复用既有 POV 盲区遮蔽逻辑，并严格限制注入条数以防上下文稀释。
    static func buildStructuredBM25FPrefetchLines(
        state: NarrativeSnapshot,
        onStageEntityIDs: Set<String>,
        povCharacterID: String?,
        cleanInstruction: String,
        tailText: String,
        domainTerms: Set<String>,
        maxOffStageEntities: Int = 2,
        maxEventsOrThreads: Int = 2
    ) -> [String] {
        let recentTail = PromptComposer.codePointTail(tailText, limit: 600)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanInstruction.isEmpty || !recentTail.isEmpty else { return [] }

        let queryTerms = buildStructuredPrefetchQuery(
            cleanInstruction: cleanInstruction,
            recentTail: recentTail,
            domainTerms: domainTerms
        )
        guard !queryTerms.isEmpty else { return [] }

        var lines: [String] = []

        // 1) 离场实体档案多字段 BM25F（排除已在场实体与已驻留 Tier 0 的常驻世界观）
        if maxOffStageEntities > 0 {
            let offStageCandidates = state.entityPages.values
                .filter { page in
                    page.enabled
                        && !onStageEntityIDs.contains(page.id)
                        && !(page.kind == .lore && page.activationMode == .always)
                }
                .sorted { lhs, rhs in
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    return lhs.id < rhs.id
                }

            if !offStageCandidates.isEmpty {
                let entityFieldSpecs: [BM25FEngine.FieldSpec] = [
                    BM25FEngine.FieldSpec(name: "title", weight: 5.0, b: 0.3),
                    BM25FEngine.FieldSpec(name: "summary", weight: 2.0, b: 0.6),
                    BM25FEngine.FieldSpec(name: "facts", weight: 1.0, b: 0.75),
                ]
                let povBlindSpots: [EpistemicBelief] = povCharacterID.map {
                    state.beliefs(for: $0).filter { !$0.knowsSecret }
                } ?? []
                let entityDocs: [BM25FEngine.Document<String>] = offStageCandidates.map { page in
                    let titleText = ([page.name] + page.aliases + page.triggerKeywords)
                        .joined(separator: " ")
                    let summaryText = ([page.identity, page.summary] + page.hardBoundaries)
                        .joined(separator: " ")
                    let factLines = state.facts(for: page.id)
                        .filter { fact in
                            povBlindSpots.isEmpty
                                || !isFactMaskedByPOVBlindSpot(fact, page: page, povBlindSpots: povBlindSpots)
                        }
                        .map { "\($0.attribute) \($0.value)" }
                    let factsText = (factLines + [page.voiceProfile]).joined(separator: " ")

                    return BM25FEngine.Document(
                        id: page.id,
                        fields: [
                            "title": ManuscriptIndex.tokenize(titleText, domainTerms: domainTerms),
                            "summary": ManuscriptIndex.tokenize(summaryText, domainTerms: domainTerms),
                            "facts": ManuscriptIndex.tokenize(factsText, domainTerms: domainTerms),
                        ]
                    )
                }
                let entityHits = BM25FEngine.rank(
                    documents: entityDocs,
                    fieldSpecs: entityFieldSpecs,
                    queryTerms: queryTerms,
                    k1: 1.5,
                    minScore: 0.85,
                    limit: maxOffStageEntities
                )
                let matchedPages = entityHits.compactMap { state.entityPages[$0.id] }
                if !matchedPages.isEmpty {
                    lines.append("【BM25F 关联离场档案】")
                    for page in matchedPages {
                        lines.append(
                            formatQueryConePageLine(
                                for: page,
                                state: state,
                                povCharacterID: povCharacterID,
                                includeInternalID: false
                            )
                        )
                    }
                }
            }
        }

        // 2) 历史关键事件与伏笔多字段 BM25F（捕捉指令提及的远期剧情承诺与前情因果）
        if maxEventsOrThreads > 0 {
            let events = state.sortedEpisodicEvents()
            let threads = state.threads.values
                .filter { $0.state == .pending || $0.state == .ready }
                .sorted { lhs, rhs in
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    return lhs.id < rhs.id
                }

            var docs: [BM25FEngine.Document<String>] = []
            var renderedByID: [String: String] = [:]

            for (idx, event) in events.enumerated() {
                let docID = "evt:\(event.id)"
                let headText = [event.title, event.arcTitle, event.scene].joined(separator: " ")
                let bodyText = [event.cause, event.development, event.outcome].joined(separator: " ")
                let recency = events.count > 1 ? Double(idx) / Double(events.count - 1) : 0.0
                docs.append(
                    BM25FEngine.Document(
                        id: docID,
                        fields: [
                            "head": ManuscriptIndex.tokenize(headText, domainTerms: domainTerms),
                            "body": ManuscriptIndex.tokenize(bodyText, domainTerms: domainTerms),
                        ],
                        recencyBias: recency
                    )
                )
                renderedByID[docID] = "- [事件] \(event.formattedSummaryLine)"
            }

            for thread in threads {
                let docID = "thr:\(thread.id)"
                let cleanCue = thread.activationCue.trimmingCharacters(in: .whitespacesAndNewlines)
                let headText = cleanCue.isEmpty ? thread.goal : cleanCue
                let bodyText = cleanCue.isEmpty ? "" : thread.goal
                docs.append(
                    BM25FEngine.Document(
                        id: docID,
                        fields: [
                            "head": ManuscriptIndex.tokenize(headText, domainTerms: domainTerms),
                            "body": ManuscriptIndex.tokenize(bodyText, domainTerms: domainTerms),
                        ]
                    )
                )
                let cue = cleanCue.isEmpty ? "" : "（线索：\(cleanCue)）"
                renderedByID[docID] = "- [伏笔·\(thread.state.displayName)] \(thread.goal)\(cue)"
            }

            if !docs.isEmpty {
                let recordFieldSpecs: [BM25FEngine.FieldSpec] = [
                    BM25FEngine.FieldSpec(name: "head", weight: 3.5, b: 0.4),
                    BM25FEngine.FieldSpec(name: "body", weight: 1.0, b: 0.75),
                ]
                let hits = BM25FEngine.rank(
                    documents: docs,
                    fieldSpecs: recordFieldSpecs,
                    queryTerms: queryTerms,
                    k1: 1.5,
                    minScore: 0.85,
                    limit: maxEventsOrThreads
                )
                let hitLines = hits.compactMap { renderedByID[$0.id] }
                if !hitLines.isEmpty {
                    lines.append("【BM25F 关联历史事件与伏笔】")
                    lines.append(contentsOf: hitLines)
                }
            }
        }

        return lines
    }

    private static func buildStructuredPrefetchQuery(
        cleanInstruction: String,
        recentTail: String,
        domainTerms: Set<String>
    ) -> [BM25FEngine.QueryTerm] {
        var terms: [BM25FEngine.QueryTerm] = []
        if !cleanInstruction.isEmpty {
            for token in ManuscriptIndex.tokenize(cleanInstruction, domainTerms: domainTerms) {
                terms.append(BM25FEngine.QueryTerm(token: token, weight: 1.5))
            }
        }
        if !recentTail.isEmpty {
            let tailWeight = cleanInstruction.isEmpty ? 1.0 : 0.6
            // 尾段正文取末尾关键专名与高区分度词元，防止长尾段噪声淹没指令意图。
            let tailEntities = ManuscriptIndex.extractDomainTermMatches(in: recentTail, domainTerms: domainTerms)
            for token in tailEntities {
                terms.append(BM25FEngine.QueryTerm(token: token, weight: tailWeight))
            }
            if cleanInstruction.isEmpty {
                let tailBodyTokens = ManuscriptIndex.tokenize(
                    recentTail,
                    domainTerms: domainTerms,
                    includeDomainMatches: false
                )
                for token in tailBodyTokens.suffix(32) {
                    terms.append(BM25FEngine.QueryTerm(token: token, weight: 0.8))
                }
            }
        }
        return BM25FEngine.deduplicateQueryTerms(terms)
    }
}
