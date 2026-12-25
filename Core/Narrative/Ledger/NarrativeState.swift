import Foundation

/// 叙事状态各持久化分区的修订号，用于 O(1) 脏检测与按需落盘。
struct SectionRevisions: Hashable {
    var lineageID: UUID = UUID()
    var storyGraph: UInt64 = 0
    var entities: UInt64 = 0
    var ledgers: UInt64 = 0
    var pyramid: UInt64 = 0
    var manifest: UInt64 = 0
}

/// 单本书的叙事状态：维护现状档案与记录（实体、事实、认知、伏笔、文风与折叠边界）以及线性剧情时间线。
struct NarrativeState: Codable, Hashable {
    static let currentSchemaVersion = 1

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case storyGraph
        case entityPages
        case activeFacts
        case epistemicBeliefs
        case threads
        case episodicEvents
        case conflictWarnings
        case pyramid
        case anchorIndex
        case reFoldBoundary
        case preservedStyle
        case latestStyleLint
        case hasLiveLedgers
        case pendingSyncNodeIDs
        case syncedManuscriptUTF16Offset
        case activePOVCharacterID
    }

    var schemaVersion: Int {
        didSet { sectionRevisions.manifest &+= 1 }
    }
    var storyGraph: StoryGraph {
        didSet { sectionRevisions.storyGraph &+= 1 }
    }
    var entityPages: [String: EntityPage] {
        didSet { sectionRevisions.entities &+= 1 }
    }
    var activeFacts: [String: WorldFactEvent] {
        didSet { sectionRevisions.ledgers &+= 1 }
    }
    var epistemicBeliefs: [String: EpistemicBelief] {
        didSet { sectionRevisions.ledgers &+= 1 }
    }
    var threads: [String: ProspectiveThread] {
        didSet { sectionRevisions.ledgers &+= 1 }
    }
    var episodicEvents: [String: EpisodicEvent] {
        didSet { sectionRevisions.ledgers &+= 1 }
    }
    var conflictWarnings: [StateConflictWarning] {
        didSet { sectionRevisions.ledgers &+= 1 }
    }
    var pyramid: NarrativePyramid {
        didSet { sectionRevisions.pyramid &+= 1 }
    }
    var anchorIndex: AnchorIndex {
        didSet { sectionRevisions.pyramid &+= 1 }
    }
    var reFoldBoundary: ReFoldBoundary {
        didSet { sectionRevisions.manifest &+= 1 }
    }
    var preservedStyle: StyleDistillation {
        didSet { sectionRevisions.manifest &+= 1 }
    }
    var latestStyleLint: StyleLintReport? {
        didSet { sectionRevisions.manifest &+= 1 }
    }
    var hasLiveLedgers: Bool {
        didSet { sectionRevisions.ledgers &+= 1 }
    }
    var pendingSyncNodeIDs: [String] {
        didSet { sectionRevisions.manifest &+= 1 }
    }
    var syncedManuscriptUTF16Offset: Int {
        didSet { sectionRevisions.manifest &+= 1 }
    }
    var activePOVCharacterID: String? {
        didSet { sectionRevisions.manifest &+= 1 }
    }

    private(set) var sectionRevisions = SectionRevisions()

    init(
        schemaVersion: Int = NarrativeState.currentSchemaVersion,
        storyGraph: StoryGraph = StoryGraph.makeInitial(),
        entityPages: [String: EntityPage] = [:],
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
        activePOVCharacterID: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.storyGraph = storyGraph
        self.entityPages = entityPages
        self.activeFacts = activeFacts
        self.epistemicBeliefs = epistemicBeliefs
        self.threads = threads
        self.episodicEvents = episodicEvents
        self.conflictWarnings = conflictWarnings
        self.pyramid = pyramid
        self.anchorIndex = anchorIndex
        self.reFoldBoundary = reFoldBoundary
        self.preservedStyle = preservedStyle
        self.latestStyleLint = latestStyleLint
        self.hasLiveLedgers = hasLiveLedgers
        self.pendingSyncNodeIDs = pendingSyncNodeIDs
        self.syncedManuscriptUTF16Offset = syncedManuscriptUTF16Offset
        self.activePOVCharacterID = activePOVCharacterID
    }

    static func == (lhs: NarrativeState, rhs: NarrativeState) -> Bool {
        lhs.schemaVersion == rhs.schemaVersion
            && lhs.storyGraph == rhs.storyGraph
            && lhs.entityPages == rhs.entityPages
            && lhs.activeFacts == rhs.activeFacts
            && lhs.epistemicBeliefs == rhs.epistemicBeliefs
            && lhs.threads == rhs.threads
            && lhs.episodicEvents == rhs.episodicEvents
            && lhs.conflictWarnings == rhs.conflictWarnings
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

    func hash(into hasher: inout Hasher) {
        hasher.combine(schemaVersion)
        hasher.combine(storyGraph)
        hasher.combine(entityPages)
        hasher.combine(activeFacts)
        hasher.combine(epistemicBeliefs)
        hasher.combine(threads)
        hasher.combine(episodicEvents)
        hasher.combine(conflictWarnings)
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

    /// 同一派生链内基于递增修订号的 `O(1)` 判等；跨独立实例回退为值语义比较。
    func hasSameRevision(as other: NarrativeState?) -> Bool {
        guard let other else { return false }
        if sectionRevisions.lineageID == other.sectionRevisions.lineageID {
            return sectionRevisions == other.sectionRevisions
                && storyGraph.lineageID == other.storyGraph.lineageID
                && storyGraph.topologyRevision == other.storyGraph.topologyRevision
        }
        return self == other
    }

    /// O(1) 读取当前活跃状态快照；尚未初始化实时账本且图中存在增量时回退重放。
    func currentState() -> NarrativeSnapshot {
        if hasLiveLedgers {
            return NarrativeSnapshot(
                atNodeID: storyGraph.headNodeID,
                pathNodeIDs: [storyGraph.headNodeID],
                entityPages: entityPages,
                activeFacts: activeFacts,
                factHistory: [],
                epistemicBeliefs: epistemicBeliefs,
                threads: threads,
                episodicEvents: episodicEvents,
                pyramid: pyramid,
                conflictWarnings: conflictWarnings
            )
        }
        if let replayed = try? storyGraph.replay(to: storyGraph.headNodeID) {
            return replayed
        }
        return NarrativeSnapshot(
            atNodeID: storyGraph.headNodeID,
            pathNodeIDs: [storyGraph.headNodeID],
            entityPages: entityPages,
            activeFacts: activeFacts,
            factHistory: [],
            epistemicBeliefs: epistemicBeliefs,
            threads: threads,
            episodicEvents: episodicEvents,
            pyramid: pyramid,
            conflictWarnings: conflictWarnings
        )
    }

    func materializedState(at nodeID: String? = nil) throws -> NarrativeSnapshot {
        if nodeID == nil || nodeID == storyGraph.headNodeID, hasLiveLedgers {
            return currentState()
        }
        return try storyGraph.replay(to: nodeID ?? storyGraph.headNodeID)
    }

    /// 对现状账本执行确定性单步归约，并将已接受的实体合并同步至辅助索引与视角状态。
    @discardableResult
    mutating func applyLedgerDelta(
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
    mutating func amendHeadLedger(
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
    mutating func deleteEntityPage(id: String) -> Bool {
        guard entityPages.removeValue(forKey: id) != nil else { return false }
        activeFacts = activeFacts.filter { $0.value.entityID != id }
        epistemicBeliefs = epistemicBeliefs.filter { $0.value.characterID != id }
        for key in Array(episodicEvents.keys) {
            episodicEvents[key]?.participantEntityIDs.removeAll { $0 == id }
        }
        if activePOVCharacterID == id {
            activePOVCharacterID = nil
        }
        hasLiveLedgers = true
        return true
    }

    /// 沿当前头节点重放情节图谱，并将结果同步至叙事状态现状账本。
    @discardableResult
    mutating func synchronizeMaterializedHead() throws -> NarrativeSnapshot {
        let state = try storyGraph.replay(to: storyGraph.headNodeID)
        applyMaterializedState(state)
        return state
    }

    /// 按当前头节点重放并重对齐活账本，仅保留全局实体档案并过滤已删实体的残留事实、认知与参与者。
    mutating func realignLedgersToHead() {
        guard var replayed = try? storyGraph.replay(to: storyGraph.headNodeID) else { return }
        let globalPages = entityPages
        let replayedPages = replayed.entityPages
        replayed.entityPages = globalPages
        replayed.activeFacts = replayed.activeFacts.filter { _, fact in
            globalPages[fact.entityID] != nil || replayedPages[fact.entityID] == nil
        }
        replayed.epistemicBeliefs = replayed.epistemicBeliefs.filter { _, belief in
            globalPages[belief.characterID] != nil || replayedPages[belief.characterID] == nil
        }
        for key in Array(replayed.episodicEvents.keys) {
            replayed.episodicEvents[key]?.participantEntityIDs.removeAll { entityID in
                globalPages[entityID] == nil && replayedPages[entityID] != nil
            }
        }
        for entityID in Array(replayed.entityPages.keys) {
            let factIDs = replayed.facts(for: entityID).map(\.id)
            replayed.entityPages[entityID]?.currentFactIDs = factIDs
        }
        applyMaterializedState(replayed)
    }

    private mutating func applyMaterializedState(_ state: NarrativeSnapshot) {
        entityPages = state.entityPages
        activeFacts = state.activeFacts
        epistemicBeliefs = state.epistemicBeliefs
        threads = state.threads
        episodicEvents = state.episodicEvents
        conflictWarnings = state.conflictWarnings
        pyramid = state.pyramid
        hasLiveLedgers = true
    }
}
