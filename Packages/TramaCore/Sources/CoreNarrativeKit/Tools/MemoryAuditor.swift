import CoreTextKit
import CoreModelKit
import Foundation

/// 离线记忆审计发现的问题类别。
public enum MemoryIssueKind: String, Codable, Hashable, Sendable {
    case staleBelief
    case entityPageBloat
    case overdueThread
    case ungroundedFact
}

/// 可执行的记忆整理动作类型。
public enum MemoryCleanupAction: String, Codable, Hashable, Sendable {
    case syncLatestFact
    case compactEntityPage
    case promoteThreadReady
    case manualReview
}

/// 离线记忆审计问题严重度，按优先级从高到低排序展示与建议清理。
public enum MemoryIssueSeverity: Int, Codable, Hashable, Comparable, Sendable {
    case low = 1
    case medium = 2
    case high = 3

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// 离线记忆审计命中的单条可操作发现。
public struct MemoryFinding: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var kind: MemoryIssueKind
    public var severity: MemoryIssueSeverity
    public var targetID: String
    public var title: String
    public var detail: String
    public var anchor: TextSpanAnchor?
    public var action: MemoryCleanupAction

    public var suggestedAction: String {
        switch action {
        case .syncLatestFact:
            return "同步角色认知至最新客观事实"
        case .compactEntityPage:
            return "精简摘要、合并重复底线并清理旧冲突提示"
        case .promoteThreadReady:
            return "将待回收伏笔标记为可回收"
        case .manualReview:
            return "人工核对原始依据与设定"
        }
    }

    public init(
        id: String,
        kind: MemoryIssueKind,
        severity: MemoryIssueSeverity,
        targetID: String,
        title: String,
        detail: String,
        anchor: TextSpanAnchor? = nil,
        action: MemoryCleanupAction
    ) {
        self.id = id
        self.kind = kind
        self.severity = severity
        self.targetID = targetID
        self.title = title
        self.detail = detail
        self.anchor = anchor
        self.action = action
    }
}

/// 离线记忆审计汇总报告，包含所有结构化问题与人类可读摘要。
public struct MemoryAuditReport: Codable, Hashable, Sendable {
    public var findings: [MemoryFinding]
    public var auditedNodeID: String
    public var auditedAt: Date
    public var summary: String

    public init(
        findings: [MemoryFinding] = [],
        auditedNodeID: String,
        auditedAt: Date = Date(),
        summary: String
    ) {
        self.findings = findings
        self.auditedNodeID = auditedNodeID
        self.auditedAt = auditedAt
        self.summary = summary
    }
}

/// 离线记忆审计与压缩器：
/// 对照分支剧情图当前头节点的物化状态与正文原页，排查过时认知、实体页膨胀、无凭据推断与超时伏笔，
/// 并通过当前头节点的确定性账本修订补丁完成安全清理。
public enum MemoryAuditor {

    public static func audit(
        workspace: NarrativeState,
        manuscriptPages: [String] = [],
        now: Date = Date()
    ) throws -> MemoryAuditReport {
        let headID = workspace.storyGraph.headNodeID
        let state = workspace.currentState()
        let depthByNodeID = workspace.storyGraph.nodeDepthByID(to: headID)
        let headDepth = max(0, depthByNodeID.count - 1)

        var findings: [MemoryFinding] = []
        findings.append(
            contentsOf: auditBeliefs(
                state: state,
                depthByNodeID: depthByNodeID,
                manuscriptPages: manuscriptPages
            )
        )
        findings.append(contentsOf: auditEntityPages(state: state))
        findings.append(
            contentsOf: auditThreads(
                state: state,
                depthByNodeID: depthByNodeID,
                headDepth: headDepth
            )
        )

        findings.sort { lhs, rhs in
            if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
            if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
            return lhs.targetID < rhs.targetID
        }

        return MemoryAuditReport(
            findings: findings,
            auditedNodeID: headID,
            auditedAt: now,
            summary: makeSummary(findings: findings)
        )
    }

    /// 为选定的审计发现向当前头节点追加整理补丁并归约现状账本，
    /// 不新增剧情节点，同时确保重放不丢失清理结果。
    @discardableResult
    public static func applyCleanup(
        findings: [MemoryFinding],
        workspace: inout NarrativeState,
        now: Date = Date()
    ) throws -> Int {
        guard !findings.isEmpty else { return 0 }
        let headID = workspace.storyGraph.headNodeID
        let state = workspace.currentState()
        let depthByNodeID = workspace.storyGraph.nodeDepthByID(to: headID)

        var replacementsByEntity: [String: EntityPage] = [:]
        var alignedBeliefsBySlot: [String: EpistemicBelief] = [:]
        var threadEventsByID: [String: ProspectiveThreadEvent] = [:]
        var factRetractionsBySlot: [String: WorldFactEvent] = [:]
        var cleanedCount = 0

        for finding in findings {
            switch finding.action {
            case .compactEntityPage:
                guard var page = replacementsByEntity[finding.targetID] ?? state.entityPages[finding.targetID],
                      !page.isLocked else {
                    continue
                }
                let pageChanged = compactEntityPage(&page, now: now)
                let trimmedFacts = trimExcessFacts(
                    for: page.id,
                    in: state,
                    nodeID: headID,
                    now: now
                )
                if pageChanged {
                    replacementsByEntity[page.id] = page
                }
                for retraction in trimmedFacts {
                    factRetractionsBySlot[retraction.slotKey] = retraction
                }
                if pageChanged || !trimmedFacts.isEmpty {
                    cleanedCount += 1
                }

            case .syncLatestFact:
                guard let belief = state.epistemicBeliefs[finding.targetID],
                      belief.knowsSecret,
                      let latestFact = matchingLatestFact(
                          for: belief,
                          in: state,
                          depthByNodeID: depthByNodeID
                      )
                else {
                    continue
                }
                let aligned = EpistemicBelief(
                    id: belief.id,
                    characterID: belief.characterID,
                    topic: belief.topic,
                    believedTruth: latestFact.value,
                    knowsSecret: true,
                    authority: max(belief.authority, latestFact.authority),
                    updatedAtNodeID: headID,
                    quoteAnchor: latestFact.quoteAnchor,
                    updatedAt: now
                )
                alignedBeliefsBySlot[belief.slotKey] = aligned
                cleanedCount += 1

            case .promoteThreadReady:
                guard let thread = state.threads[finding.targetID],
                      thread.state == .pending,
                      threadEventsByID[thread.id] == nil
                else {
                    continue
                }
                let event = ProspectiveThreadEvent(
                    threadID: thread.id,
                    kind: .promoteReady,
                    authority: max(thread.authority, .canonProseQuote),
                    nodeID: headID,
                    createdAt: now
                )
                threadEventsByID[thread.id] = event
                cleanedCount += 1

            case .manualReview:
                continue
            }
        }

        let replacements = replacementsByEntity.values.sorted { $0.id < $1.id }
        let beliefs = alignedBeliefsBySlot.values.sorted { $0.slotKey < $1.slotKey }
        let threadEvents = threadEventsByID.values.sorted { $0.threadID < $1.threadID }
        let factRetractions = factRetractionsBySlot.values.sorted { $0.slotKey < $1.slotKey }
        guard !replacements.isEmpty || !beliefs.isEmpty || !threadEvents.isEmpty || !factRetractions.isEmpty else {
            return 0
        }

        let delta = PlotNodeDelta(
            entityPageReplacements: replacements,
            factEvents: factRetractions,
            epistemicBeliefs: beliefs,
            threadEvents: threadEvents
        )
        _ = try workspace.amendHeadLedger(delta, timestamp: now)
        return cleanedCount
    }

    public static func matchingLatestFact(
        for belief: EpistemicBelief,
        in state: NarrativeSnapshot,
        depthByNodeID: [String: Int],
        factsByEntity: [String: [WorldFactEvent]]? = nil
    ) -> WorldFactEvent? {
        let beliefDepth = depthByNodeID[belief.updatedAtNodeID] ?? 0
        let beliefIsDirect = belief.updatedAtNodeID == "direct"

        if let exactFact = state.activeFacts[belief.slotKey],
           !exactFact.isRetracted,
           exactFact.authority >= belief.authority,
           exactFact.nodeID != "direct",
           let factDepth = depthByNodeID[exactFact.nodeID],
           (factDepth > beliefDepth
               || (factDepth == beliefDepth && !beliefIsDirect && exactFact.createdAt > belief.updatedAt)),
           exactFact.value != belief.believedTruth {
            return exactFact
        }

        let cleanTopic = belief.topic.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTruth = belief.believedTruth.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerTopic = cleanTopic.lowercased()
        let lowerTruth = cleanTruth.lowercased()

        let entityFacts = factsByEntity?[belief.characterID] ?? state.facts(for: belief.characterID)
        let candidates = entityFacts.compactMap { fact -> (fact: WorldFactEvent, depth: Int)? in
            guard !fact.isRetracted,
                  fact.authority >= max(belief.authority, .canonProseQuote),
                  fact.nodeID != "direct",
                  let factDepth = depthByNodeID[fact.nodeID],
                  (factDepth > beliefDepth
                      || (factDepth == beliefDepth && !beliefIsDirect && fact.createdAt > belief.updatedAt)),
                  fact.value != belief.believedTruth else {
                return nil
            }
            let rawAttr = fact.attribute.trimmingCharacters(in: .whitespacesAndNewlines)
            let attrBody = FactAttribute.body(of: rawAttr)
            let lowerRawAttr = rawAttr.lowercased()
            let lowerAttrBody = attrBody.lowercased()
            let lowerValue = fact.value.lowercased()

            let topicHitsFact = cleanTopic.count >= 2 && (
                lowerRawAttr == lowerTopic
                    || lowerAttrBody == lowerTopic
                    || (cleanTopic.count >= 3 && (lowerRawAttr.contains(lowerTopic) || lowerAttrBody.contains(lowerTopic) || lowerValue.contains(lowerTopic)))
            )
            let attrHitsBelief = attrBody.count >= 2 && (
                lowerTopic == lowerAttrBody
                    || (attrBody.count >= 3 && (lowerTopic.contains(lowerAttrBody) || lowerTruth.contains(lowerAttrBody)))
            )
            guard topicHitsFact || attrHitsBelief else { return nil }
            return (fact, factDepth)
        }

        return candidates.max { lhs, rhs in
            if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
            if lhs.fact.createdAt != rhs.fact.createdAt { return lhs.fact.createdAt < rhs.fact.createdAt }
            return lhs.fact.id < rhs.fact.id
        }?.fact
    }

    // MARK: - 分类审计

    private static func auditBeliefs(
        state: NarrativeSnapshot,
        depthByNodeID: [String: Int],
        manuscriptPages: [String]
    ) -> [MemoryFinding] {
        var out: [MemoryFinding] = []
        let sortedBeliefs = state.epistemicBeliefs.values.sorted { $0.slotKey < $1.slotKey }
        var factsByEntity: [String: [WorldFactEvent]] = [:]
        for fact in state.activeFacts.values where !fact.isRetracted {
            factsByEntity[fact.entityID, default: []].append(fact)
        }

        for belief in sortedBeliefs {
            let charName = state.entityPages[belief.characterID]?.name ?? belief.characterID

            if belief.knowsSecret,
               let latestFact = matchingLatestFact(
                for: belief,
                in: state,
                depthByNodeID: depthByNodeID,
                factsByEntity: factsByEntity
            ) {
                out.append(
                    MemoryFinding(
                        id: stableID(prefix: "stale_conflict", key: belief.slotKey),
                        kind: .staleBelief,
                        severity: .high,
                        targetID: belief.slotKey,
                        title: "「\(charName)」认知与最新事实冲突（\(belief.topic)）",
                        detail: "认知停留在「\(belief.believedTruth)」，后续正文已确立「\(latestFact.value)」。",
                        anchor: latestFact.quoteAnchor ?? belief.quoteAnchor,
                        action: .syncLatestFact
                    )
                )
                continue
            }

            if !manuscriptPages.isEmpty,
               let quote = belief.quoteAnchor?.quote.trimmingCharacters(in: .whitespacesAndNewlines),
               !quote.isEmpty,
               !quoteExists(quote, in: manuscriptPages) {
                out.append(
                    MemoryFinding(
                        id: stableID(prefix: "stale_quote", key: belief.slotKey),
                        kind: .staleBelief,
                        severity: .medium,
                        targetID: belief.slotKey,
                        title: "「\(charName)」认知引用原文已失效（\(belief.topic)）",
                        detail: "原引用片段「\(quote)」在当前正文中已不存在，角色知情状态可能失真。",
                        anchor: belief.quoteAnchor,
                        action: .manualReview
                    )
                )
                continue
            }

            if belief.authority == .inferredByAI, belief.quoteAnchor == nil {
                out.append(
                    MemoryFinding(
                        id: stableID(prefix: "ungrounded_belief", key: belief.slotKey),
                        kind: .ungroundedFact,
                        severity: .low,
                        targetID: belief.slotKey,
                        title: "「\(charName)」存在缺少原文依据的记录（\(belief.topic)）",
                        detail: "当前记录「\(belief.believedTruth)」缺少正文原文依据。",
                        anchor: nil,
                        action: .manualReview
                    )
                )
            }
        }
        return out
    }

    private static func auditEntityPages(state: NarrativeSnapshot) -> [MemoryFinding] {
        var out: [MemoryFinding] = []
        let sortedPages = state.entityPages.values.sorted { $0.id < $1.id }
        let summaryLimit = NarrativeConfig.MemoryAudit.summaryLengthLimit
        let boundaryLimit = NarrativeConfig.MemoryAudit.hardBoundaryCountLimit
        let factLimit = NarrativeConfig.MemoryAudit.activeFactCountLimit
        var activeFactsByEntity: [String: Int] = [:]
        for fact in state.activeFacts.values where !fact.isRetracted {
            if !fact.attribute.hasPrefix("relation:") && !fact.attribute.hasPrefix("memory:") {
                activeFactsByEntity[fact.entityID, default: 0] += 1
            }
        }

        for page in sortedPages {
            guard !page.isLocked else { continue }
            let activeFactCount = activeFactsByEntity[page.id, default: 0]
            let duplicateBoundaries = hasDuplicateStrings(page.hardBoundaries)

            var reasons: [String] = []
            if page.summary.count > summaryLimit {
                reasons.append("摘要长度 \(page.summary.count) 字（超过 \(summaryLimit)）")
            }
            if page.conflictWarnings.count >= 3 {
                reasons.append("积压 \(page.conflictWarnings.count) 条冲突提示")
            }
            if duplicateBoundaries || page.hardBoundaries.count > boundaryLimit {
                reasons.append("行为底线冗余（共 \(page.hardBoundaries.count) 条）")
            }
            if activeFactCount > factLimit {
                reasons.append("已知事实达到 \(activeFactCount) 条（超过 \(factLimit)）")
            }

            guard !reasons.isEmpty else { continue }
            out.append(
                MemoryFinding(
                    id: stableID(prefix: "bloat", key: page.id),
                    kind: .entityPageBloat,
                    severity: .medium,
                    targetID: page.id,
                    title: "「\(page.name)」档案过长",
                    detail: reasons.joined(separator: "；") + "。",
                    anchor: nil,
                    action: .compactEntityPage
                )
            )
        }
        return out
    }

    private static func auditThreads(
        state: NarrativeSnapshot,
        depthByNodeID: [String: Int],
        headDepth: Int
    ) -> [MemoryFinding] {
        var out: [MemoryFinding] = []
        let activeThreads = state.threads.values
            .filter { !$0.state.isTerminal }
            .sorted { $0.id < $1.id }
        let readyAge = NarrativeConfig.MemoryAudit.readyThreadAgeThreshold
        let pendingAge = NarrativeConfig.MemoryAudit.pendingThreadAgeThreshold

        for thread in activeThreads {
            let plantedDepth = depthByNodeID[thread.plantedAtNodeID] ?? 0
            let ageNodes = max(0, headDepth - plantedDepth)
            let cleanupAction: MemoryCleanupAction = thread.state == .pending
                ? .promoteThreadReady
                : .manualReview

            if let horizon = thread.intendedHorizonNodeOffset, ageNodes > horizon {
                out.append(
                    MemoryFinding(
                        id: stableID(prefix: "overdue_horizon", key: thread.id),
                        kind: .overdueThread,
                        severity: .high,
                        targetID: thread.id,
                        title: "伏笔「\(thread.goal)」已超出预期回收跨度",
                        detail: "已推进 \(ageNodes) 幕，超过预设跨度（\(horizon) 幕）。",
                        anchor: thread.evidenceAnchors.last,
                        action: cleanupAction
                    )
                )
            } else if (thread.state == .ready && ageNodes >= readyAge)
                        || (thread.state == .pending && ageNodes >= pendingAge) {
                let threshold = thread.state == .ready ? readyAge : pendingAge
                out.append(
                    MemoryFinding(
                        id: stableID(prefix: "overdue_stalled", key: thread.id),
                        kind: .overdueThread,
                        severity: .medium,
                        targetID: thread.id,
                        title: "伏笔「\(thread.goal)」久未推进",
                        detail: "停留在当前状态已达 \(ageNodes) 幕（建议跨度 \(threshold) 幕）。",
                        anchor: thread.evidenceAnchors.last,
                        action: cleanupAction
                    )
                )
            }
        }
        return out
    }

    // MARK: - 清理与统计辅助

    private static func quoteExists(_ quote: String, in pages: [String]) -> Bool {
        if pages.contains(where: { $0.contains(quote) }) {
            return true
        }
        guard pages.count >= 2 else { return false }
        let overlap = quote.count
        for index in 0..<(pages.count - 1) {
            let seam = String(pages[index].suffix(overlap)) + String(pages[index + 1].prefix(overlap))
            if seam.contains(quote) {
                return true
            }
        }
        return false
    }

    private static func trimExcessFacts(
        for entityID: String,
        in state: NarrativeSnapshot,
        nodeID: String,
        now: Date
    ) -> [WorldFactEvent] {
        let factLimit = NarrativeConfig.MemoryAudit.activeFactCountLimit
        let nonRelationFacts = state.activeFacts.values.filter {
            $0.entityID == entityID
                && !$0.isRetracted
                && !$0.attribute.hasPrefix("relation:")
                && !$0.attribute.hasPrefix("memory:")
        }
        let excessCount = nonRelationFacts.count - factLimit
        guard excessCount > 0 else { return [] }

        let rankedForTrim = nonRelationFacts.sorted { lhs, rhs in
            if lhs.authority != rhs.authority { return lhs.authority < rhs.authority }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }
        return rankedForTrim.prefix(excessCount).map { fact in
            WorldFactEvent(
                id: "\(nodeID)_compact_retract_\(ContentHash.of(fact.id).prefix(8))",
                entityID: fact.entityID,
                attribute: fact.attribute,
                value: fact.value,
                nodeID: nodeID,
                authority: fact.authority,
                supersedesEventID: fact.id,
                quoteAnchor: nil,
                isRetracted: true,
                createdAt: now
            )
        }
    }

    private static func compactEntityPage(_ page: inout EntityPage, now: Date) -> Bool {
        var changed = false

        let target = NarrativeConfig.MemoryAudit.summaryCompactTarget
        if page.summary.count > target {
            page.summary = NarrativeText.trimToSentenceBoundary(page.summary, maxLength: target)
            changed = true
        }

        let cleanBoundaries = deduplicatedStrings(page.hardBoundaries)
        let cappedBoundaries = Array(
            cleanBoundaries.prefix(NarrativeConfig.MemoryAudit.hardBoundaryCountLimit)
        )
        if cappedBoundaries != page.hardBoundaries {
            page.hardBoundaries = cappedBoundaries
            changed = true
        }

        let trimmedWarnings = Array(
            deduplicatedStrings(page.conflictWarnings)
                .suffix(NarrativeConfig.MemoryAudit.conflictWarningTrimLimit)
        )
        if trimmedWarnings != page.conflictWarnings {
            page.conflictWarnings = trimmedWarnings
            changed = true
        }

        if changed {
            page.updatedAt = now
        }
        return changed
    }

    private static func hasDuplicateStrings(_ items: [String]) -> Bool {
        var seen = Set<String>()
        for raw in items {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty || !seen.insert(clean).inserted {
                return true
            }
        }
        return false
    }

    private static func deduplicatedStrings(_ items: [String]) -> [String] {
        NarrativeText.deduplicatedNonEmptyStrings(items)
    }

    private static func stableID(prefix: String, key: String) -> String {
        let digest = String(ContentHash.of(key).prefix(12))
        return "\(prefix)_\(digest)"
    }

    private static func makeSummary(findings: [MemoryFinding]) -> String {
        guard !findings.isEmpty else {
            return "核查完成，档案、角色认知与伏笔均无异常。"
        }
        let highCount = findings.filter { $0.severity == .high }.count
        let mediumCount = findings.filter { $0.severity == .medium }.count
        let lowCount = findings.filter { $0.severity == .low }.count
        return "发现 \(findings.count) 项待处理（高 \(highCount) / 中 \(mediumCount) / 低 \(lowCount)）。"
    }
}
