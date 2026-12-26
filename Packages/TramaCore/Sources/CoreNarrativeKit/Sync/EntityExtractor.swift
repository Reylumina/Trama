import CoreModelKit
import Foundation

/// 档案提取器：从正文末尾或指定片区增量提取、更新四类档案（人物、地点、物件、世界观），
/// 通过强校验实体解析与 `ExtractionSchema` DTO 对齐合并，并保留 `isLocked` 人工锁定档案。
public enum EntityExtractor {

    public static func buildExtractionPayload(
        manuscriptTail: String,
        leadingContext: String = "",
        existingPages: [EntityPage],
        existingFactsByEntity: [String: [WorldFactEvent]] = [:],
        targetKind: EntityKind? = nil,
        includeFacts: Bool = false
    ) -> (messages: [LLMMessage], mapping: EntityResolver.ExtractionIDMapping) {
        let scanText = leadingContext.isEmpty ? manuscriptTail : (leadingContext + "\n" + manuscriptTail)
        let relevantPages = EntityResolver.prioritizeEntitiesByKindQuota(
            existingPages,
            in: scanText,
            targetKind: targetKind
        )
        let relevantFacts = collectRelevantFacts(
            for: relevantPages,
            existingFactsByEntity: existingFactsByEntity,
            perEntityLimit: NarrativeConfig.EntityPromptQuota.factsPerEntity
        )
        let mapping = EntityResolver.ExtractionIDMapping.build(
            entities: relevantPages,
            facts: relevantFacts
        )

        let systemPrompt = NarrativePromptRegistry.entityExtractionSystemPrompt(
            targetKind: targetKind,
            includeFacts: includeFacts
        )

        var userLines: [String] = []
        if !relevantPages.isEmpty {
            userLines.append("【现有档案（对照完整现状决定是否需要变更，引用请填短编号 E1/F1…）】")
            for page in relevantPages {
                userLines.append(
                    contentsOf: formatExistingPagePromptLines(
                        page: page,
                        facts: existingFactsByEntity[page.id] ?? [],
                        mapping: mapping
                    )
                )
            }
        }
        let cleanLeading = leadingContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanLeading.isEmpty {
            userLines.append("【前情参考（只读，仅用于确认人称指代与承接上文，禁止重复抽取）】")
            userLines.append(cleanLeading)
            userLines.append("【本段待提取正文】")
            userLines.append(manuscriptTail)
        } else {
            userLines.append("【正文参考片段】")
            userLines.append(manuscriptTail)
        }

        return (
            messages: [
                .system(systemPrompt),
                .user(userLines.joined(separator: "\n")),
            ],
            mapping: mapping
        )
    }

    /// 统一生成新建实体的确定性持久化 ID，全管线共用同一格式。
    public static func makeDeterministicEntityID(
        kind: EntityKind,
        name: String,
        usedIDs: inout Set<String>
    ) -> String {
        var slugIndex = 0
        var candidateID = ""
        repeat {
            let seed = slugIndex == 0
                ? "\(kind.rawValue):\(name)"
                : "\(kind.rawValue):\(name):\(slugIndex)"
            candidateID = "\(kind.rawValue)_\(ContentHash.of(seed).prefix(12))"
            slugIndex += 1
        } while !usedIDs.insert(candidateID).inserted
        return candidateID
    }

    // MARK: - 终态实体整理 Pass（仅清理档案与近况，不修改剧情线）

    /// 筛选全书同步后需要执行终态整理的实体：多轮反复修改、活跃近况膨胀、摘要过长或存在跨字段重复。
    public static func entitiesNeedingConsolidation(
        pages: [EntityPage],
        factsByEntity: [String: [WorldFactEvent]],
        touchCounts: [String: Int],
        limit: Int = NarrativeConfig.EntityPromptQuota.consolidationEntities
    ) -> [EntityPage] {
        guard !pages.isEmpty, limit > 0 else { return [] }
        return pages
            .filter { page in
                guard !page.isLocked else { return false }
                let touches = touchCounts[page.id, default: 0]
                let factCount = factsByEntity[page.id]?.count ?? 0
                return touches >= NarrativeConfig.Consolidation.minTouchCount
                    || factCount >= NarrativeConfig.Consolidation.minFactCount
                    || page.summary.count > NarrativeConfig.EntityFieldLimit.summary
                    || EntityResolver.hasDuplicateSentencesAcrossFields(in: page)
            }
            .sorted { lhs, rhs in
                let lhsScore = touchCounts[lhs.id, default: 0] * 2 + (factsByEntity[lhs.id]?.count ?? 0)
                let rhsScore = touchCounts[rhs.id, default: 0] * 2 + (factsByEntity[rhs.id]?.count ?? 0)
                if lhsScore != rhsScore { return lhsScore > rhsScore }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id < rhs.id
            }
            .prefix(limit)
            .map { $0 }
    }

    public static func buildConsolidationPayload(
        pages: [EntityPage],
        factsByEntity: [String: [WorldFactEvent]]
    ) -> (messages: [LLMMessage], mapping: EntityResolver.ExtractionIDMapping) {
        let relevantFacts = collectRelevantFacts(
            for: pages,
            existingFactsByEntity: factsByEntity,
            perEntityLimit: 16
        )
        let mapping = EntityResolver.ExtractionIDMapping.build(
            entities: pages,
            facts: relevantFacts
        )

        let systemPrompt = NarrativePromptRegistry.consolidationSystemPrompt

        var userLines = ["【待整理实体与当前近况（引用请填短编号 E1/F1…）】"]
        for page in pages {
            userLines.append(
                contentsOf: formatExistingPagePromptLines(
                    page: page,
                    facts: factsByEntity[page.id] ?? [],
                    mapping: mapping,
                    factLimit: 16
                )
            )
        }

        return (
            messages: [
                .system(systemPrompt),
                .user(userLines.joined(separator: "\n")),
            ],
            mapping: mapping
        )
    }

    public static func collectRelevantFacts(
        for pages: [EntityPage],
        existingFactsByEntity: [String: [WorldFactEvent]],
        perEntityLimit: Int
    ) -> [WorldFactEvent] {
        guard perEntityLimit > 0 else { return [] }
        var out: [WorldFactEvent] = []
        for page in pages {
            let facts = (existingFactsByEntity[page.id] ?? [])
                .filter { !$0.isRetracted }
                .sorted { lhs, rhs in
                    if lhs.attribute != rhs.attribute { return lhs.attribute < rhs.attribute }
                    return lhs.id < rhs.id
                }
                .prefix(perEntityLimit)
            out.append(contentsOf: facts)
        }
        return out
    }

    private static func formatExistingPagePromptLines(
        page: EntityPage,
        facts: [WorldFactEvent],
        mapping: EntityResolver.ExtractionIDMapping,
        factLimit: Int = 8
    ) -> [String] {
        let shortID = mapping.entities.shortID(for: page.id) ?? page.id
        let aliasText = page.aliases.isEmpty ? "" : "（别名：\(page.aliases.joined(separator: "、"))）"
        var lines = ["- \(shortID) | [\(page.kind.rawValue)] \(page.name)\(aliasText)"]
        let cleanIdentity = page.identity.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanIdentity.isEmpty {
            lines.append("  \(page.kind.identityLabel)：\(cleanIdentity)")
        }
        let cleanSummary = page.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSummary.isEmpty {
            lines.append("  \(page.kind.summaryLabel)：\(cleanSummary)")
        }
        if page.kind == .character {
            let cleanVoice = page.voiceProfile.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanVoice.isEmpty {
                lines.append("  说话风格：\(cleanVoice)")
            }
        }
        if !page.hardBoundaries.isEmpty {
            lines.append("  \(page.kind.boundariesLabel)：\(page.hardBoundaries.joined(separator: "；"))")
        }
        let activeFacts = facts
            .filter { !$0.isRetracted }
            .sorted { lhs, rhs in
                if lhs.attribute != rhs.attribute { return lhs.attribute < rhs.attribute }
                return lhs.id < rhs.id
            }
        if !activeFacts.isEmpty {
            let factTokens = activeFacts.prefix(max(0, factLimit)).map { fact in
                let fShort = mapping.facts.shortID(for: fact.id) ?? fact.id
                return "\(fShort)[\(fact.attribute)]=\(fact.value)"
            }
            lines.append("  当前近况：" + factTokens.joined(separator: "；"))
        }
        return lines
    }
}
