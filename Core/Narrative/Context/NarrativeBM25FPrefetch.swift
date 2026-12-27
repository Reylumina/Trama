import CoreTextKit
import Foundation
import CoreNarrativeKit

extension ContextOrchestrator {

    /// 单轮直出模式下的结构化多字段 BM25F 预检：
    /// 在不依赖模型 Tool Calling 的前提下，按当前指令与尾段正文一次性检索高相关的离场实体档案与历史事件/伏笔，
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
        let recentTail = UTF16Boundary.codePointTail(tailText, limit: 600)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanInstruction.isEmpty || !recentTail.isEmpty else { return [] }

        let queryTerms = buildStructuredPrefetchQuery(
            cleanInstruction: cleanInstruction,
            recentTail: recentTail,
            domainTerms: domainTerms
        )
        guard !queryTerms.isEmpty else { return [] }

        let povFilter = POVBlindSpotFilter(povCharacterID: povCharacterID, state: state)
        var lines: [String] = []
        if maxOffStageEntities > 0 {
            lines.append(
                contentsOf: buildOffStageEntityPrefetchLines(
                    state: state,
                    onStageEntityIDs: onStageEntityIDs,
                    povCharacterID: povCharacterID,
                    povFilter: povFilter,
                    queryTerms: queryTerms,
                    domainTerms: domainTerms,
                    limit: maxOffStageEntities
                )
            )
        }
        if maxEventsOrThreads > 0 {
            lines.append(
                contentsOf: buildEventAndThreadPrefetchLines(
                    state: state,
                    povFilter: povFilter,
                    queryTerms: queryTerms,
                    domainTerms: domainTerms,
                    limit: maxEventsOrThreads
                )
            )
        }
        return lines
    }

    private static func buildOffStageEntityPrefetchLines(
        state: NarrativeSnapshot,
        onStageEntityIDs: Set<String>,
        povCharacterID: String?,
        povFilter: POVBlindSpotFilter,
        queryTerms: [BM25FEngine.QueryTerm],
        domainTerms: Set<String>,
        limit: Int
    ) -> [String] {
        // 排除已在场实体与已驻留 Tier 0 的常驻世界观。
        let offStageCandidates = state.entityPages.values
            .filter { page in
                page.enabled
                    && !onStageEntityIDs.contains(page.id)
                    && !(page.kind == .lore && page.activationMode == .always)
            }
            .sorted {
                (-$0.updatedAt.timeIntervalSinceReferenceDate, $0.id)
                    < (-$1.updatedAt.timeIntervalSinceReferenceDate, $1.id)
            }
        guard !offStageCandidates.isEmpty else { return [] }

        let entityDocs = offStageCandidates.map {
            makeOffStageEntityDocument(
                page: $0,
                state: state,
                povFilter: povFilter,
                domainTerms: domainTerms
            )
        }
        let fieldSpecs = [
            BM25FEngine.FieldSpec(name: "title", weight: 5.0, b: 0.3),
            BM25FEngine.FieldSpec(name: "summary", weight: 2.0, b: 0.6),
            BM25FEngine.FieldSpec(name: "facts", weight: 1.0, b: 0.75),
        ]
        let matchedPages = BM25FEngine.rank(
            documents: entityDocs,
            fieldSpecs: fieldSpecs,
            queryTerms: queryTerms,
            k1: 1.5,
            minScore: 0.85,
            limit: limit
        ).compactMap { state.entityPages[$0.id] }
        guard !matchedPages.isEmpty else { return [] }

        return ["【BM25F 关联离场档案】"] + matchedPages.map {
            formatQueryConePageLine(
                for: $0,
                state: state,
                povCharacterID: povCharacterID,
                includeInternalID: false
            )
        }
    }

    private static func makeOffStageEntityDocument(
        page rawPage: EntityPage,
        state: NarrativeSnapshot,
        povFilter: POVBlindSpotFilter,
        domainTerms: Set<String>
    ) -> BM25FEngine.Document<String> {
        let page = povFilter.redactedPage(for: rawPage)
        let titleText = ([page.name] + page.aliases + page.triggerKeywords).joined(separator: " ")
        let summaryText = ([page.identity, page.summary] + page.hardBoundaries).joined(separator: " ")
        let factLines = povFilter.visibleFacts(for: rawPage, in: state)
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

    private static func buildEventAndThreadPrefetchLines(
        state: NarrativeSnapshot,
        povFilter: POVBlindSpotFilter,
        queryTerms: [BM25FEngine.QueryTerm],
        domainTerms: Set<String>,
        limit: Int
    ) -> [String] {
        let events = state.sortedEpisodicEvents().filter { event in
            let combined = [event.title, event.arcTitle, event.scene, event.cause, event.development, event.outcome]
                .joined(separator: " ")
            return !povFilter.masks(text: combined)
        }
        let threads = state.threads.values
            .filter {
                ($0.state == .pending || $0.state == .ready)
                    && !povFilter.masks(text: $0.goal + " " + $0.activationCue)
            }
            .sorted {
                (-$0.updatedAt.timeIntervalSinceReferenceDate, $0.id)
                    < (-$1.updatedAt.timeIntervalSinceReferenceDate, $1.id)
            }

        var docs: [BM25FEngine.Document<String>] = []
        var renderedByID: [String: String] = [:]

        for (idx, event) in events.enumerated() {
            let recency = events.count > 1 ? Double(idx) / Double(events.count - 1) : 0.0
            let docID = "evt:\(event.id)"
            docs.append(
                BM25FEngine.Document(
                    id: docID,
                    fields: [
                        "head": ManuscriptIndex.tokenize([event.title, event.arcTitle, event.scene].joined(separator: " "), domainTerms: domainTerms),
                        "body": ManuscriptIndex.tokenize([event.cause, event.development, event.outcome].joined(separator: " "), domainTerms: domainTerms),
                    ],
                    recencyBias: recency
                )
            )
            renderedByID[docID] = "- [事件] \(event.formattedSummaryLine)"
        }

        for thread in threads {
            let docID = "thr:\(thread.id)"
            let cleanCue = thread.activationCue.trimmingCharacters(in: .whitespacesAndNewlines)
            docs.append(
                BM25FEngine.Document(
                    id: docID,
                    fields: [
                        "head": ManuscriptIndex.tokenize(cleanCue.isEmpty ? thread.goal : cleanCue, domainTerms: domainTerms),
                        "body": ManuscriptIndex.tokenize(cleanCue.isEmpty ? "" : thread.goal, domainTerms: domainTerms),
                    ]
                )
            )
            let cue = cleanCue.isEmpty ? "" : "（线索：\(cleanCue)）"
            renderedByID[docID] = "- [伏笔·\(thread.state.displayName)] \(thread.goal)\(cue)"
        }
        guard !docs.isEmpty else { return [] }

        let recordFieldSpecs = [
            BM25FEngine.FieldSpec(name: "head", weight: 3.5, b: 0.4),
            BM25FEngine.FieldSpec(name: "body", weight: 1.0, b: 0.75),
        ]
        let hitLines = BM25FEngine.rank(
            documents: docs,
            fieldSpecs: recordFieldSpecs,
            queryTerms: queryTerms,
            k1: 1.5,
            minScore: 0.85,
            limit: limit
        ).compactMap { renderedByID[$0.id] }
        guard !hitLines.isEmpty else { return [] }
        return ["【BM25F 关联历史事件与伏笔】"] + hitLines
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
