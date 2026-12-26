import CoreContextKit
import Foundation

/// 单本书的叙事状态：维护现状档案与记录（实体、事实、认知、伏笔、文风与折叠边界）以及线性剧情时间线。
public struct NarrativeState: Codable, Hashable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var storyGraph: StoryGraph
    public var entityPages: [String: EntityPage]
    public var ledger: NarrativeLedger
    public var pyramid: NarrativePyramid
    public var anchorIndex: AnchorIndex
    public var reFoldBoundary: ReFoldBoundary
    public var preservedStyle: StyleDistillation
    public var latestStyleLint: StyleLintReport?
    public var hasLiveLedgers: Bool
    public var pendingSyncNodeIDs: [String]
    public var syncedManuscriptUTF16Offset: Int
    public var activePOVCharacterID: String?
    /// 单调递增的状态代际号，用于判定写回快照是否仍属于当前提交代际。
    public var revision: UInt64

    public var activeFacts: [String: WorldFactEvent] {
        get { ledger.activeFacts }
        set { ledger.activeFacts = newValue }
    }

    public var epistemicBeliefs: [String: EpistemicBelief] {
        get { ledger.epistemicBeliefs }
        set { ledger.epistemicBeliefs = newValue }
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

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, storyGraph, entityPages, ledger, pyramid, anchorIndex
        case reFoldBoundary, preservedStyle, latestStyleLint, hasLiveLedgers
        case pendingSyncNodeIDs, syncedManuscriptUTF16Offset, activePOVCharacterID, revision
        case activeFacts, epistemicBeliefs, threads, episodicEvents, conflictWarnings
    }

    public init(
        schemaVersion: Int = NarrativeState.currentSchemaVersion,
        storyGraph: StoryGraph = StoryGraph.makeInitial(),
        entityPages: [String: EntityPage] = [:],
        ledger: NarrativeLedger? = nil,
        activeFacts: [String: WorldFactEvent] = [:],
        epistemicBeliefs: [String: EpistemicBelief] = [:],
        threads: [String: ProspectiveThread] = [:],
        episodicEvents: [String: EpisodicEvent] = [:],
        conflictWarnings: [StateConflictWarning] = [],
        pyramid: NarrativePyramid = NarrativePyramid(),
        anchorIndex: AnchorIndex = AnchorIndex(),
        reFoldBoundary: ReFoldBoundary = ReFoldBoundary(),
        preservedStyle: StyleDistillation = StyleDistillation(),
        latestStyleLint: StyleLintReport? = nil,
        hasLiveLedgers: Bool = false,
        pendingSyncNodeIDs: [String] = [],
        syncedManuscriptUTF16Offset: Int = 0,
        activePOVCharacterID: String? = nil,
        revision: UInt64 = 0
    ) {
        self.schemaVersion = schemaVersion
        self.storyGraph = storyGraph
        self.entityPages = entityPages
        self.ledger = ledger ?? NarrativeLedger(
            headNodeID: storyGraph.headNodeID,
            activeFacts: activeFacts,
            epistemicBeliefs: epistemicBeliefs,
            threads: threads,
            episodicEvents: episodicEvents,
            conflictWarnings: conflictWarnings
        )
        self.pyramid = pyramid
        self.anchorIndex = anchorIndex
        self.reFoldBoundary = reFoldBoundary
        self.preservedStyle = preservedStyle
        self.latestStyleLint = latestStyleLint
        self.hasLiveLedgers = hasLiveLedgers
        self.pendingSyncNodeIDs = pendingSyncNodeIDs
        self.syncedManuscriptUTF16Offset = syncedManuscriptUTF16Offset
        self.activePOVCharacterID = activePOVCharacterID
        self.revision = revision
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedGraph = try c.decodeIfPresent(StoryGraph.self, forKey: .storyGraph)
            ?? StoryGraph.makeInitial()
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? Self.currentSchemaVersion
        self.storyGraph = decodedGraph
        self.entityPages = try c.decodeIfPresent([String: EntityPage].self, forKey: .entityPages) ?? [:]
        if let decodedLedger = try c.decodeIfPresent(NarrativeLedger.self, forKey: .ledger) {
            self.ledger = decodedLedger
        } else {
            self.ledger = NarrativeLedger(
                headNodeID: decodedGraph.headNodeID,
                activeFacts: try c.decodeIfPresent([String: WorldFactEvent].self, forKey: .activeFacts) ?? [:],
                epistemicBeliefs: try c.decodeIfPresent([String: EpistemicBelief].self, forKey: .epistemicBeliefs) ?? [:],
                threads: try c.decodeIfPresent([String: ProspectiveThread].self, forKey: .threads) ?? [:],
                episodicEvents: try c.decodeIfPresent([String: EpisodicEvent].self, forKey: .episodicEvents) ?? [:],
                conflictWarnings: try c.decodeIfPresent([StateConflictWarning].self, forKey: .conflictWarnings) ?? []
            )
        }
        self.pyramid = try c.decodeIfPresent(NarrativePyramid.self, forKey: .pyramid) ?? NarrativePyramid()
        self.anchorIndex = try c.decodeIfPresent(AnchorIndex.self, forKey: .anchorIndex) ?? AnchorIndex()
        self.reFoldBoundary = try c.decodeIfPresent(ReFoldBoundary.self, forKey: .reFoldBoundary)
            ?? ReFoldBoundary()
        self.preservedStyle = try c.decodeIfPresent(StyleDistillation.self, forKey: .preservedStyle)
            ?? StyleDistillation()
        self.latestStyleLint = try c.decodeIfPresent(StyleLintReport.self, forKey: .latestStyleLint)
        self.hasLiveLedgers = try c.decodeIfPresent(Bool.self, forKey: .hasLiveLedgers) ?? false
        self.pendingSyncNodeIDs = try c.decodeIfPresent([String].self, forKey: .pendingSyncNodeIDs) ?? []
        self.syncedManuscriptUTF16Offset = try c.decodeIfPresent(
            Int.self,
            forKey: .syncedManuscriptUTF16Offset
        ) ?? 0
        self.activePOVCharacterID = try c.decodeIfPresent(String.self, forKey: .activePOVCharacterID)
        self.revision = try c.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(storyGraph, forKey: .storyGraph)
        try c.encode(entityPages, forKey: .entityPages)
        try c.encode(ledger, forKey: .ledger)
        try c.encode(pyramid, forKey: .pyramid)
        try c.encode(anchorIndex, forKey: .anchorIndex)
        try c.encode(reFoldBoundary, forKey: .reFoldBoundary)
        try c.encode(preservedStyle, forKey: .preservedStyle)
        try c.encodeIfPresent(latestStyleLint, forKey: .latestStyleLint)
        try c.encode(hasLiveLedgers, forKey: .hasLiveLedgers)
        try c.encode(pendingSyncNodeIDs, forKey: .pendingSyncNodeIDs)
        try c.encode(syncedManuscriptUTF16Offset, forKey: .syncedManuscriptUTF16Offset)
        try c.encodeIfPresent(activePOVCharacterID, forKey: .activePOVCharacterID)
        try c.encode(revision, forKey: .revision)
    }

    /// 以完整值快照判断两份叙事状态是否一致。
    public func hasSameRevision(as other: NarrativeState?) -> Bool {
        guard let other else { return false }
        return self == other
    }

    public static func == (lhs: NarrativeState, rhs: NarrativeState) -> Bool {
        lhs.schemaVersion == rhs.schemaVersion
            && lhs.storyGraph == rhs.storyGraph
            && lhs.entityPages == rhs.entityPages
            && lhs.ledger.activeFacts == rhs.ledger.activeFacts
            && lhs.ledger.factHistory == rhs.ledger.factHistory
            && lhs.ledger.epistemicBeliefs == rhs.ledger.epistemicBeliefs
            && lhs.ledger.beliefHistory == rhs.ledger.beliefHistory
            && lhs.ledger.threads == rhs.ledger.threads
            && lhs.ledger.episodicEvents == rhs.ledger.episodicEvents
            && lhs.ledger.conflictWarnings == rhs.ledger.conflictWarnings
            && lhs.pyramid == rhs.pyramid
            && lhs.anchorIndex == rhs.anchorIndex
            && lhs.reFoldBoundary == rhs.reFoldBoundary
            && lhs.preservedStyle == rhs.preservedStyle
            && lhs.latestStyleLint == rhs.latestStyleLint
            && lhs.hasLiveLedgers == rhs.hasLiveLedgers
            && lhs.pendingSyncNodeIDs == rhs.pendingSyncNodeIDs
            && lhs.syncedManuscriptUTF16Offset == rhs.syncedManuscriptUTF16Offset
            && lhs.activePOVCharacterID == rhs.activePOVCharacterID
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(schemaVersion)
        hasher.combine(storyGraph)
        hasher.combine(entityPages)
        hasher.combine(ledger.activeFacts)
        hasher.combine(ledger.factHistory)
        hasher.combine(ledger.epistemicBeliefs)
        hasher.combine(ledger.beliefHistory)
        hasher.combine(ledger.threads)
        hasher.combine(ledger.episodicEvents)
        hasher.combine(ledger.conflictWarnings)
        hasher.combine(pyramid)
        hasher.combine(anchorIndex)
        hasher.combine(reFoldBoundary)
        hasher.combine(preservedStyle)
        hasher.combine(latestStyleLint)
        hasher.combine(hasLiveLedgers)
        hasher.combine(pendingSyncNodeIDs)
        hasher.combine(syncedManuscriptUTF16Offset)
        hasher.combine(activePOVCharacterID)
    }

    /// O(1) 读取当前活跃状态快照；尚未初始化实时账本且图中存在增量时回退重放。
    public func currentState() -> NarrativeSnapshot {
        if hasLiveLedgers {
            var currentLedger = ledger
            currentLedger.headNodeID = storyGraph.headNodeID
            return NarrativeSnapshot(
                atNodeID: storyGraph.headNodeID,
                pathNodeIDs: [storyGraph.headNodeID],
                entityPages: entityPages,
                ledger: currentLedger,
                pyramid: pyramid
            )
        }
        if let replayed = try? storyGraph.replay(to: storyGraph.headNodeID) {
            return replayed
        }
        return NarrativeSnapshot(
            atNodeID: storyGraph.headNodeID,
            pathNodeIDs: [storyGraph.headNodeID],
            entityPages: entityPages,
            ledger: ledger,
            pyramid: pyramid
        )
    }

    public func materializedState(at nodeID: String? = nil) throws -> NarrativeSnapshot {
        if nodeID == nil || nodeID == storyGraph.headNodeID, hasLiveLedgers {
            return currentState()
        }
        return try storyGraph.replay(to: nodeID ?? storyGraph.headNodeID)
    }

    /// 对现状账本执行确定性单步归约，并将已接受的实体合并同步至辅助索引与视角状态。
    @discardableResult
    public mutating func applyLedgerDelta(
        _ delta: PlotNodeDelta,
        sourceNodeID: String = "direct",
        timestamp: Date = Date()
    ) -> NarrativeSnapshot {
        var state = currentState()
        let acceptedMerges = StateReducer.apply(
            delta: delta,
            nodeID: sourceNodeID,
            timestamp: timestamp,
            to: &state
        )
        applyMaterializedState(state)
        if !acceptedMerges.isEmpty {
            applyEntityMergesToAuxiliaryState(acceptedMerges)
        }
        return state
    }

    /// 将非剧情类账本修订（核查整理、手动设定编辑、档案提取与去重整理等）直接挂接到当前头节点。
    @discardableResult
    public mutating func amendHeadLedger(
        _ delta: PlotNodeDelta,
        timestamp: Date = Date()
    ) throws -> NarrativeSnapshot {
        guard !delta.isEmpty else { return currentState() }
        let headID = storyGraph.headNodeID
        try storyGraph.amendNode(headID, delta: delta)
        return applyLedgerDelta(delta, sourceNodeID: headID, timestamp: timestamp)
    }

    private mutating func applyEntityMergesToAuxiliaryState(_ merges: [EntityMergeDirective]) {
        var anchorChanged = false
        for merge in merges where merge.sourceID != merge.targetID {
            if activePOVCharacterID == merge.sourceID {
                activePOVCharacterID = merge.targetID
            }
            for idx in anchorIndex.anchors.indices
            where anchorIndex.anchors[idx].canonicalEntityID == merge.sourceID {
                anchorIndex.anchors[idx].canonicalEntityID = merge.targetID
                anchorChanged = true
            }
        }
        if anchorChanged {
            anchorIndex.version += 1
        }
    }

    /// 删除指定设定实体，并级联清理绑定到该实体的客观事实与私有认知。
    @discardableResult
    public mutating func deleteEntityPage(id: String) -> Bool {
        guard entityPages[id] != nil else { return false }
        let delta = PlotNodeDelta(deletedEntityIDs: [id])
        _ = try? amendHeadLedger(delta)
        return entityPages[id] == nil
    }

    /// 沿当前头节点重放情节图谱，并将结果同步至叙事状态现状账本。
    @discardableResult
    public mutating func synchronizeMaterializedHead() throws -> NarrativeSnapshot {
        let state = try storyGraph.replay(to: storyGraph.headNodeID)
        applyMaterializedState(state)
        return state
    }

    /// 按当前头节点重放并重对齐活账本，保留全局实体档案并回填事实索引。
    public mutating func realignLedgersToHead() {
        guard var replayed = try? storyGraph.replay(to: storyGraph.headNodeID) else { return }
        replayed.entityPages = entityPages
        for entityID in Array(replayed.entityPages.keys) {
            let factIDs = replayed.facts(for: entityID).map(\.id)
            replayed.entityPages[entityID]?.currentFactIDs = factIDs
        }
        applyMaterializedState(replayed)
    }

    private mutating func applyMaterializedState(_ state: NarrativeSnapshot) {
        entityPages = state.entityPages
        var materializedLedger = state.ledger
        materializedLedger.factHistory = []
        materializedLedger.beliefHistory = []
        materializedLedger.headNodeID = storyGraph.headNodeID
        ledger = materializedLedger
        revision &+= 1
        pyramid = state.pyramid
        hasLiveLedgers = true
        if let pov = activePOVCharacterID, state.entityPages[pov] == nil {
            activePOVCharacterID = nil
        }
    }
}
