import CoreModelKit
import Foundation

/// 前瞻伏笔状态迁移的单步事件。
public struct ProspectiveThreadEvent: Identifiable, Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case plant
        case promoteReady
        case markEnacted
        case markSatisfied
        case invalidate
        case updateMetadata
    }

    public var id: String
    public var threadID: String
    public var kind: Kind
    public var goal: String?
    public var activationCue: String?
    public var recurrence: RecurrenceKind?
    public var relatedEntityIDs: [String]?
    public var intendedHorizonNodeOffset: Int?
    public var evidenceAnchor: TextSpanAnchor?
    public var authority: AuthorityRank
    public var nodeID: String
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        threadID: String,
        kind: Kind,
        goal: String? = nil,
        activationCue: String? = nil,
        recurrence: RecurrenceKind? = nil,
        relatedEntityIDs: [String]? = nil,
        intendedHorizonNodeOffset: Int? = nil,
        evidenceAnchor: TextSpanAnchor? = nil,
        authority: AuthorityRank = .canonProseQuote,
        nodeID: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.threadID = threadID
        self.kind = kind
        self.goal = goal
        self.activationCue = activationCue
        self.recurrence = recurrence
        self.relatedEntityIDs = relatedEntityIDs
        self.intendedHorizonNodeOffset = intendedHorizonNodeOffset
        self.evidenceAnchor = evidenceAnchor
        self.authority = authority
        self.nodeID = nodeID
        self.createdAt = createdAt
    }
}

/// 实体合并指令：将重复建档的 `sourceID` 并入 `targetID`，随剧情节点记录以支持重放与撤销。
public struct EntityMergeDirective: Codable, Hashable, Sendable {
    public var sourceID: String
    public var targetID: String
    public var canonicalName: String
    public var extraAliases: [String]
    public var mergedAt: Date

    public init(
        sourceID: String,
        targetID: String,
        canonicalName: String = "",
        extraAliases: [String] = [],
        mergedAt: Date = Date()
    ) {
        self.sourceID = sourceID
        self.targetID = targetID
        self.canonicalName = canonicalName
        self.extraAliases = extraAliases
        self.mergedAt = mergedAt
    }
}

/// 单个剧情节点附带的增量变更，交由 `StateReducer` 统一合并。
public struct PlotNodeDelta: Codable, Hashable, Sendable {
    public var entityPageUpserts: [EntityPage]
    /// 整页替换实体档案（用于作者手改或清理），重放时直接覆盖同名字段。
    public var entityPageReplacements: [EntityPage]
    /// 删除指定实体档案及其级联事实、认知与事件参与关系。
    @DefaultEmptyArray<String> public var deletedEntityIDs: [String]
    /// 仅作者显式编辑实体页时为 `true`；后台自动抽取为 `false`，避免覆盖锁定档案。
    public var allowLockedEntityOverwrite: Bool
    /// 重复实体合并指令：合并档案并迁移关联事实、认知、事件与伏笔。
    public var entityMerges: [EntityMergeDirective]
    public var factEvents: [WorldFactEvent]
    public var epistemicBeliefs: [EpistemicBelief]
    public var threadEvents: [ProspectiveThreadEvent]
    public var episodicEvents: [EpisodicEvent]
    public var removedEpisodicEventIDs: [String]
    public var pyramidPatch: NarrativePyramidPatch?

    public var isEmpty: Bool {
        entityPageUpserts.isEmpty
            && entityPageReplacements.isEmpty
            && deletedEntityIDs.isEmpty
            && entityMerges.isEmpty
            && factEvents.isEmpty
            && epistemicBeliefs.isEmpty
            && threadEvents.isEmpty
            && episodicEvents.isEmpty
            && removedEpisodicEventIDs.isEmpty
            && pyramidPatch == nil
    }

    public init(
        entityPageUpserts: [EntityPage] = [],
        entityPageReplacements: [EntityPage] = [],
        deletedEntityIDs: [String] = [],
        allowLockedEntityOverwrite: Bool = false,
        entityMerges: [EntityMergeDirective] = [],
        factEvents: [WorldFactEvent] = [],
        epistemicBeliefs: [EpistemicBelief] = [],
        threadEvents: [ProspectiveThreadEvent] = [],
        episodicEvents: [EpisodicEvent] = [],
        removedEpisodicEventIDs: [String] = [],
        pyramidPatch: NarrativePyramidPatch? = nil
    ) {
        self.entityPageUpserts = entityPageUpserts
        self.entityPageReplacements = entityPageReplacements
        self.deletedEntityIDs = deletedEntityIDs
        self.allowLockedEntityOverwrite = allowLockedEntityOverwrite
        self.entityMerges = entityMerges
        self.factEvents = factEvents
        self.epistemicBeliefs = epistemicBeliefs
        self.threadEvents = threadEvents
        self.episodicEvents = episodicEvents
        self.removedEpisodicEventIDs = removedEpisodicEventIDs
        self.pyramidPatch = pyramidPatch
    }
}

/// 被确定性规则拦截的低权威覆写或重复伏笔触发告警，保留供作者确认。
public struct StateConflictWarning: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var entityID: String
    public var attribute: String
    public var existingEventID: String
    public var existingAuthority: AuthorityRank
    public var existingValue: String
    public var rejectedEventID: String
    public var rejectedAuthority: AuthorityRank
    public var rejectedValue: String
    public var nodeID: String
    public var message: String

    public init(
        id: String = UUID().uuidString,
        entityID: String,
        attribute: String,
        existingEventID: String,
        existingAuthority: AuthorityRank,
        existingValue: String,
        rejectedEventID: String,
        rejectedAuthority: AuthorityRank,
        rejectedValue: String,
        nodeID: String,
        message: String
    ) {
        self.id = id
        self.entityID = entityID
        self.attribute = attribute
        self.existingEventID = existingEventID
        self.existingAuthority = existingAuthority
        self.existingValue = existingValue
        self.rejectedEventID = rejectedEventID
        self.rejectedAuthority = rejectedAuthority
        self.rejectedValue = rejectedValue
        self.nodeID = nodeID
        self.message = message
    }
}

/// 叙事账本的七张核心表：事实、事实历史、认知、认知历史、伏笔、关键事件与冲突提示。
public struct NarrativeLedger: Codable, Hashable, Sendable {
    public var headNodeID: String?
    public var activeFacts: [String: WorldFactEvent]
    public var factHistory: [WorldFactEvent]
    public var epistemicBeliefs: [String: EpistemicBelief]
    public var beliefHistory: [EpistemicBelief]
    public var threads: [String: ProspectiveThread]
    public var episodicEvents: [String: EpisodicEvent]
    public var conflictWarnings: [StateConflictWarning]

    public init(
        headNodeID: String? = nil,
        activeFacts: [String: WorldFactEvent] = [:],
        factHistory: [WorldFactEvent] = [],
        epistemicBeliefs: [String: EpistemicBelief] = [:],
        beliefHistory: [EpistemicBelief] = [],
        threads: [String: ProspectiveThread] = [:],
        episodicEvents: [String: EpisodicEvent] = [:],
        conflictWarnings: [StateConflictWarning] = []
    ) {
        self.headNodeID = headNodeID
        self.activeFacts = activeFacts
        self.factHistory = factHistory
        self.epistemicBeliefs = epistemicBeliefs
        self.beliefHistory = beliefHistory
        self.threads = threads
        self.episodicEvents = episodicEvents
        self.conflictWarnings = conflictWarnings
    }

    /// 从工作区物化当前账本表；事实与认知历史仅在内存快照中保留。
    public init(state: NarrativeState) {
        self = state.hasLiveLedgers ? state.ledger : state.currentState().ledger
        self.headNodeID = state.storyGraph.headNodeID
        self.factHistory = []
        self.beliefHistory = []
    }

    private enum CodingKeys: String, CodingKey {
        case headNodeID
        case activeFacts
        case factHistory
        case epistemicBeliefs
        case beliefHistory
        case threads
        case episodicEvents
        case conflictWarnings
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let headNodeID = try c.decodeIfPresent(String.self, forKey: .headNodeID)
        let activeFacts = try c.decodeIfPresent([String: WorldFactEvent].self, forKey: .activeFacts) ?? [:]
        let factHistory = try c.decodeIfPresent([WorldFactEvent].self, forKey: .factHistory) ?? []
        let epistemicBeliefs = try c.decodeIfPresent([String: EpistemicBelief].self, forKey: .epistemicBeliefs) ?? [:]
        let beliefHistory = try c.decodeIfPresent([EpistemicBelief].self, forKey: .beliefHistory) ?? []
        let threads = try c.decodeIfPresent([String: ProspectiveThread].self, forKey: .threads) ?? [:]
        let episodicEvents = try c.decodeIfPresent([String: EpisodicEvent].self, forKey: .episodicEvents) ?? [:]
        let conflictWarnings = try c.decodeIfPresent([StateConflictWarning].self, forKey: .conflictWarnings) ?? []
        self.init(
            headNodeID: headNodeID,
            activeFacts: activeFacts,
            factHistory: factHistory,
            epistemicBeliefs: epistemicBeliefs,
            beliefHistory: beliefHistory,
            threads: threads,
            episodicEvents: episodicEvents,
            conflictWarnings: conflictWarnings
        )
    }

    public var hasAnyContent: Bool {
        !activeFacts.isEmpty
            || !epistemicBeliefs.isEmpty
            || !threads.isEmpty
            || !episodicEvents.isEmpty
            || !conflictWarnings.isEmpty
    }
}

/// 沿剧情图重放至指定节点后得到的确定性叙事状态快照。
public struct NarrativeSnapshot: Codable, Hashable, Sendable {
    public var atNodeID: String
    public var pathNodeIDs: [String]
    public var entityPages: [String: EntityPage]
    public var ledger: NarrativeLedger
    public var pyramid: NarrativePyramid

    public var activeFacts: [String: WorldFactEvent] {
        get { ledger.activeFacts }
        set { ledger.activeFacts = newValue }
    }

    public var factHistory: [WorldFactEvent] {
        get { ledger.factHistory }
        set { ledger.factHistory = newValue }
    }

    public var epistemicBeliefs: [String: EpistemicBelief] {
        get { ledger.epistemicBeliefs }
        set { ledger.epistemicBeliefs = newValue }
    }

    public var beliefHistory: [EpistemicBelief] {
        get { ledger.beliefHistory }
        set { ledger.beliefHistory = newValue }
    }

    public var threads: [String: ProspectiveThread] {
        get { ledger.threads }
        set { ledger.threads = newValue }
    }

    public var episodicEvents: [String: EpisodicEvent] {
        get { ledger.episodicEvents }
        set { ledger.episodicEvents = newValue }
    }

    public var conflictWarnings: [StateConflictWarning] {
        get { ledger.conflictWarnings }
        set { ledger.conflictWarnings = newValue }
    }

    public init(
        atNodeID: String,
        pathNodeIDs: [String] = [],
        entityPages: [String: EntityPage] = [:],
        activeFacts: [String: WorldFactEvent] = [:],
        factHistory: [WorldFactEvent] = [],
        epistemicBeliefs: [String: EpistemicBelief] = [:],
        beliefHistory: [EpistemicBelief] = [],
        threads: [String: ProspectiveThread] = [:],
        episodicEvents: [String: EpisodicEvent] = [:],
        pyramid: NarrativePyramid = NarrativePyramid(),
        conflictWarnings: [StateConflictWarning] = []
    ) {
        self.atNodeID = atNodeID
        self.pathNodeIDs = pathNodeIDs
        self.entityPages = entityPages
        self.ledger = NarrativeLedger(
            activeFacts: activeFacts,
            factHistory: factHistory,
            epistemicBeliefs: epistemicBeliefs,
            beliefHistory: beliefHistory,
            threads: threads,
            episodicEvents: episodicEvents,
            conflictWarnings: conflictWarnings
        )
        self.pyramid = pyramid
    }

    public init(
        atNodeID: String,
        pathNodeIDs: [String] = [],
        entityPages: [String: EntityPage] = [:],
        ledger: NarrativeLedger,
        pyramid: NarrativePyramid = NarrativePyramid()
    ) {
        self.atNodeID = atNodeID
        self.pathNodeIDs = pathNodeIDs
        self.entityPages = entityPages
        var currentLedger = ledger
        currentLedger.headNodeID = atNodeID
        self.ledger = currentLedger
        self.pyramid = pyramid
    }

    public func facts(for entityID: String) -> [WorldFactEvent] {
        activeFacts.values
            .filter { $0.entityID == entityID && !$0.isRetracted }
            .sorted { lhs, rhs in
                if lhs.attribute != rhs.attribute { return lhs.attribute < rhs.attribute }
                return lhs.id < rhs.id
            }
    }

    public func beliefs(for characterID: String) -> [EpistemicBelief] {
        epistemicBeliefs.values
            .filter { $0.characterID == characterID && !$0.isRetracted }
            .sorted { lhs, rhs in
                if lhs.topic != rhs.topic { return lhs.topic < rhs.topic }
                return lhs.id < rhs.id
            }
    }

    public func sortedEpisodicEvents() -> [EpisodicEvent] {
        episodicEvents.values.sorted { lhs, rhs in
            if lhs.status != rhs.status {
                return lhs.status == .ongoing
            }
            let lhsOffset = lhs.firstSeenUTF16Offset ?? lhs.quoteAnchor?.utf16Start
            let rhsOffset = rhs.firstSeenUTF16Offset ?? rhs.quoteAnchor?.utf16Start
            if let l = lhsOffset, let r = rhsOffset, l != r {
                return l > r
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.id < rhs.id
        }
    }

    public func events(for entityID: String) -> [EpisodicEvent] {
        sortedEpisodicEvents().filter { $0.participantEntityIDs.contains(entityID) }
    }

    /// 解析启用中的 POV 角色，并返回其尚未掌握的盲区主题。
    public func blindSpotBeliefs(for characterID: String?) -> [EpistemicBelief] {
        guard let characterID, entityPages[characterID]?.enabled == true else { return [] }
        return beliefs(for: characterID).filter { !$0.knowsSecret }
    }

    /// 判断客观事实是否命中指定盲区：同槽位直接遮蔽，同主体且属性或值命中主题时遮蔽。
    public func masks(
        fact: WorldFactEvent,
        page: EntityPage,
        by blindSpots: [EpistemicBelief]
    ) -> Bool {
        guard !blindSpots.isEmpty else { return false }
        let rawAttr = fact.attribute.trimmingCharacters(in: .whitespacesAndNewlines)
        let localizedAttr = FactAttribute.localized(rawAttr)
        let attrBody = FactAttribute.body(of: rawAttr)
        let pageName = page.name.trimmingCharacters(in: .whitespacesAndNewlines)

        let lowerRawAttr = rawAttr.lowercased()
        let lowerLocalizedAttr = localizedAttr.lowercased()
        let lowerAttrBody = attrBody.lowercased()
        let lowerValue = fact.value.lowercased()
        let lowerPageName = pageName.lowercased()

        return blindSpots.contains { belief in
            if belief.slotKey == fact.slotKey {
                return true
            }
            let topic = belief.topic.trimmingCharacters(in: .whitespacesAndNewlines)
            guard topic.count >= 2 else { return false }
            let lowerTopic = topic.lowercased()
            let sameSubject = belief.characterID == fact.entityID
                || (!lowerPageName.isEmpty && lowerTopic.contains(lowerPageName))
            guard sameSubject else { return false }

            return lowerRawAttr.contains(lowerTopic)
                || lowerLocalizedAttr.contains(lowerTopic)
                || (localizedAttr.count >= 2 && lowerTopic.contains(lowerLocalizedAttr))
                || (!lowerAttrBody.isEmpty && lowerAttrBody.contains(lowerTopic))
                || (attrBody.count >= 2 && lowerTopic.contains(lowerAttrBody))
                || lowerValue.contains(lowerTopic)
        }
    }

    public func visibleFacts(
        for page: EntityPage,
        blindSpots: [EpistemicBelief]
    ) -> [WorldFactEvent] {
        facts(for: page.id).filter { !masks(fact: $0, page: page, by: blindSpots) }
    }

    public func isBeliefVisible(
        _ belief: EpistemicBelief,
        pageID: String,
        povCharacterID: String?
    ) -> Bool {
        guard let povCharacterID else { return true }
        return pageID == povCharacterID || !belief.knowsSecret
    }

    public func visibleBeliefs(
        for page: EntityPage,
        povCharacterID: String?
    ) -> [EpistemicBelief] {
        return beliefs(for: page.id).filter {
            isBeliefVisible($0, pageID: page.id, povCharacterID: povCharacterID)
        }
    }

    /// 收集所有启用实体的专名词典（姓名、别名、触发词），供 BM25F 索引缓存与查询共享。
    public func domainTerms() -> Set<String> {
        var terms = Set<String>()
        for page in entityPages.values where page.enabled {
            let candidates = [page.name] + page.aliases + page.triggerKeywords
            for raw in candidates {
                let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.count >= 2 { terms.insert(clean) }
            }
        }
        return terms
    }

    /// 生成轻量顶层目录索引，供模型按需下沉查阅实体独立页：
    /// 单行简介限长防膨胀，近期活跃实体优先，并为未决伏笔预留独立名额避免被实体挤出目录。
    public func bookIndexLines(maxLines: Int = 200) -> [String] {
        guard maxLines > 0 else { return [] }
        var lines: [String] = []

        let enabledEntities = entityPages.values
            .filter(\.enabled)
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
                if lhs.name != rhs.name { return lhs.name < rhs.name }
                return lhs.id < rhs.id
            }

        let activeThreads = threads.values
            .filter { !$0.state.isTerminal }
            .sorted { lhs, rhs in
                if (lhs.state == .ready) != (rhs.state == .ready) { return lhs.state == .ready }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id < rhs.id
            }

        let reservedForThreads = activeThreads.isEmpty ? 0 : min(activeThreads.count, max(1, maxLines / 5))
        let entityLimit = max(0, maxLines - reservedForThreads)

        for page in enabledEntities.prefix(entityLimit) {
            let aliasSuffix = page.aliases.isEmpty ? "" : "（别名：\(page.aliases.joined(separator: "、"))）"
            let rawBrief = !page.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? page.summary
                : page.identity
            let clippedBrief = compactDirectoryBrief(rawBrief, maxLength: NarrativeConfig.EntityFieldLimit.directoryBrief)
            if clippedBrief.isEmpty {
                lines.append("- [实体:\(page.kind.rawValue)/\(page.id)] \(page.name)\(aliasSuffix)")
            } else {
                lines.append("- [实体:\(page.kind.rawValue)/\(page.id)] \(page.name)\(aliasSuffix)：\(clippedBrief)")
            }
        }

        let remainingCapacity = max(0, maxLines - lines.count)
        for thread in activeThreads.prefix(remainingCapacity) {
            let clippedGoal = compactDirectoryBrief(thread.goal, maxLength: NarrativeConfig.EntityFieldLimit.threadGoalBrief)
            lines.append("- [伏笔:\(thread.state.rawValue)/\(thread.id)] \(clippedGoal)")
        }

        return Array(lines.prefix(maxLines))
    }

    private func compactDirectoryBrief(_ raw: String, maxLength: Int) -> String {
        let collapsed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > maxLength, maxLength > 0 else { return collapsed }
        return String(collapsed.prefix(maxLength)) + "…"
    }
}
