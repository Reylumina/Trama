import Foundation
import Observation
import CoreNarrativeKit

/// 单本书的叙事协调器：独立管理叙事状态、防抖分文件落盘、回滚快照与增量 BM25 索引。
@MainActor
@Observable
final class NarrativeCoordinator {
    var state: NarrativeState?
    /// 叙事状态版本号，供轻量视图感知提交而不拷贝全量状态。
    var revision = 0
    /// 独立存储的最新文风体检报告，更新时不推进 `NarrativeState.revision`，避免反向触发全书核查。
    var latestStyleLint: StyleLintReport?
    /// 磁盘叙事目录损坏时阻止自动覆盖，需显式重置或覆盖导入后恢复写入。
    var isCorrupted = false
    /// 系统钥匙串暂时不可用（例如设备锁屏），阻止以空白状态覆盖现有密文文件。
    var isKeyUnavailable = false

    private var isWriteBlocked: Bool {
        isCorrupted || isKeyUnavailable
    }

    @ObservationIgnored let saveChannel = DebouncedSaveChannel<Void>(debounceInterval: .milliseconds(600))
    @ObservationIgnored private var lastSaveFailed = false
    @ObservationIgnored var lastSavedState: NarrativeState?
    @ObservationIgnored var incrementalBM25 = ManuscriptIndex.IncrementalBM25Index()

    @ObservationIgnored private let projectID: String
    @ObservationIgnored private let fileStore: FileStore
    @ObservationIgnored private let isReadOnlyProvider: () -> Bool
    @ObservationIgnored private let isSavesQuiescedProvider: () -> Bool
    @ObservationIgnored private let saveGenerationProvider: () -> Int
    @ObservationIgnored var onSaveError: ((String) -> Void)?

    struct StoryRollbackSnapshot {
        let storyGraph: StoryGraph
        let activeFacts: [String: WorldFactEvent]
        let epistemicBeliefs: [String: EpistemicBelief]
        let threads: [String: ProspectiveThread]
        let episodicEvents: [String: EpisodicEvent]
        let conflictWarnings: [StateConflictWarning]
        let pyramid: NarrativePyramid
        let hasLiveLedgers: Bool
        let pendingSyncNodeIDs: [String]
    }

    struct PreloadedState: Sendable {
        let loadState: NarrativeStore.LoadState
        let styleLint: StyleLintReport?
    }

    init(
        projectID: String,
        fileStore: FileStore,
        isReadOnly: @escaping () -> Bool,
        isSavesQuiesced: @escaping () -> Bool,
        saveGeneration: @escaping () -> Int,
        preloaded: PreloadedState? = nil
    ) {
        self.projectID = projectID
        self.fileStore = fileStore
        self.isReadOnlyProvider = isReadOnly
        self.isSavesQuiescedProvider = isSavesQuiesced
        self.saveGenerationProvider = saveGeneration
        if let preloaded {
            applyLoadState(preloaded.loadState, styleLint: preloaded.styleLint)
        } else {
            loadFromDisk(using: fileStore)
        }
    }

    // MARK: - 状态读写

    var hasUnsavedState: Bool {
        guard let current = state else { return false }
        return !current.hasSameRevision(as: lastSavedState)
    }

    var hasPendingSave: Bool {
        saveChannel.hasPendingTask
            || saveChannel.isInFlight
            || hasUnsavedState
    }

    var styleTemplate: String {
        state?.preservedStyle.styleTemplate ?? ""
    }

    @discardableResult
    func ensureState() -> NarrativeState {
        if let state { return state }
        if isWriteBlocked { return NarrativeState() }
        let workspace = makeFreshState()
        self.state = workspace
        self.revision &+= 1
        return workspace
    }

    func noteUpdated(
        _ workspace: NarrativeState,
        persistSynchronously: Bool = false
    ) {
        guard !isWriteBlocked else { return }
        var updated = workspace
        updated.revision &+= 1
        self.state = updated
        revision &+= 1
        if persistSynchronously {
            try? saveNow()
        } else {
            scheduleSave()
        }
    }

    func updateStyleLint(_ report: StyleLintReport?) {
        guard !isWriteBlocked else { return }
        latestStyleLint = report
        guard !isReadOnlyProvider(), !isSavesQuiescedProvider() else { return }
        let projectID = self.projectID
        let fileStore = self.fileStore
        let writeToken = NarrativeStore.currentWriteToken(for: projectID)
        Task(priority: .utility) {
            try? await ProjectPersistenceRuntime.runtime(for: projectID).performIO {
                fileStore.narrative.saveStyleLint(
                    report,
                    projectID: projectID,
                    expectedWriteToken: writeToken
                )
            }
        }
    }

    /// 将事实、事件、伏笔与档案变更修订到当前头节点，确保重放保留手动编辑。
    @discardableResult
    func commitDelta(
        _ delta: PlotNodeDelta,
        summary: String
    ) throws -> NarrativeSnapshot {
        guard !isWriteBlocked else {
            return NarrativeState().currentState()
        }
        var workspace = ensureState()
        guard !delta.isEmpty else {
            return workspace.currentState()
        }
        let snapshot = try workspace.amendHeadLedger(delta, timestamp: Date())
        noteUpdated(workspace)
        return snapshot
    }

    func setActivePOVCharacter(_ entityID: String?) {
        var workspace = ensureState()
        guard workspace.activePOVCharacterID != entityID else { return }
        workspace.activePOVCharacterID = entityID
        noteUpdated(workspace)
    }

    func addPlotBeat(
        summary: String,
        parentID: String? = nil
    ) throws {
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSummary.isEmpty else { return }
        var workspace = ensureState()
        let resolvedParentID = parentID ?? workspace.storyGraph.headNodeID
        let node = PlotNode(
            parentID: resolvedParentID,
            origin: .planned,
            summary: cleanSummary
        )
        try workspace.storyGraph.appendNode(node)
        noteUpdated(workspace)
    }

    @discardableResult
    func saveEntityPage(
        _ page: EntityPage,
        isReplacement: Bool = true
    ) -> Bool {
        guard !isWriteBlocked else { return false }
        var workspace = ensureState()
        let delta = isReplacement
            ? PlotNodeDelta(entityPageReplacements: [page], allowLockedEntityOverwrite: true)
            : PlotNodeDelta(entityPageUpserts: [page])
        do {
            _ = try workspace.amendHeadLedger(delta)
            noteUpdated(workspace)
            return true
        } catch {
            onSaveError?("档案保存失败：\(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func deleteEntityPage(id: String) -> Bool {
        guard !isWriteBlocked else { return false }
        var workspace = ensureState()
        guard workspace.deleteEntityPage(id: id) else { return false }
        noteUpdated(workspace)
        return true
    }

    func updateStyleTemplate(_ value: String) {
        var workspace = ensureState()
        guard workspace.preservedStyle.styleTemplate != value else { return }
        workspace.preservedStyle.styleTemplate = value
        noteUpdated(workspace)
    }

    func invalidateReFoldBoundary(fromTurnIndex turnIndex: Int) {
        guard var workspace = state else { return }
        let before = workspace.reFoldBoundary
        workspace.reFoldBoundary.invalidate(fromTurnIndex: turnIndex)
        if workspace.reFoldBoundary != before {
            noteUpdated(workspace)
        }
    }

    func domainTerms() -> Set<String> {
        state?.currentState().domainTerms() ?? []
    }

    // MARK: - 回滚与重置

    /// 随撤回或回退对话修剪关联剧情节拍，同步重对齐叙事账本并保存快照供撤销恢复。
    @discardableResult
    func pruneStoryNodes(
        forMessageIDs messageIDs: Set<String>,
        removedUserContents: [String] = []
    ) -> StoryRollbackSnapshot? {
        guard var workspace = state,
              !messageIDs.isEmpty || !removedUserContents.isEmpty else { return nil }
        let previousSnapshot = StoryRollbackSnapshot(
            storyGraph: workspace.storyGraph,
            activeFacts: workspace.activeFacts,
            epistemicBeliefs: workspace.epistemicBeliefs,
            threads: workspace.threads,
            episodicEvents: workspace.episodicEvents,
            conflictWarnings: workspace.conflictWarnings,
            pyramid: workspace.pyramid,
            hasLiveLedgers: workspace.hasLiveLedgers,
            pendingSyncNodeIDs: workspace.pendingSyncNodeIDs
        )
        let headID = previousSnapshot.storyGraph.headNodeID
        let trimmedInstructions = removedUserContents
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let removed = workspace.storyGraph.pruneSubtree { node in
            if let sourceID = node.sourceMessageID, messageIDs.contains(sourceID) {
                return true
            }
            if node.id == headID, node.manuscriptAnchor == nil {
                let summary = node.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                if !summary.isEmpty && trimmedInstructions.contains(where: { $0 == summary || $0.hasPrefix(summary) }) {
                    return true
                }
            }
            return false
        }
        guard !removed.isEmpty else { return nil }
        let remainingNodes = workspace.storyGraph.nodes
        workspace.pendingSyncNodeIDs.removeAll { remainingNodes[$0] == nil }
        workspace.realignLedgersToHead()
        noteUpdated(workspace)
        return previousSnapshot
    }

    /// 撤销撤回或回退时还原剧情时间线与叙事账本，保留全局实体档案当前状态。
    func restoreStoryRollback(_ snapshot: StoryRollbackSnapshot) {
        var workspace = ensureState()
        workspace.storyGraph = snapshot.storyGraph
        workspace.activeFacts = snapshot.activeFacts
        workspace.epistemicBeliefs = snapshot.epistemicBeliefs
        workspace.threads = snapshot.threads
        workspace.episodicEvents = snapshot.episodicEvents
        workspace.conflictWarnings = snapshot.conflictWarnings
        workspace.pyramid = snapshot.pyramid
        workspace.hasLiveLedgers = snapshot.hasLiveLedgers
        workspace.pendingSyncNodeIDs = snapshot.pendingSyncNodeIDs
        noteUpdated(workspace)
    }

    /// 重置损坏的叙事目录并重新初始化可写工作区。
    func resetCorruptedState(now: Date = Date()) {
        guard !isReadOnlyProvider() else { return }
        NarrativeStore.advanceWriteToken(for: projectID)
        CommitCoordinator.cancelPendingSync(projectID: projectID)
        saveChannel.invalidateAndReset()

        try? fileStore.narrative.resetWorkspace(projectID: projectID)
        isCorrupted = false
        isKeyUnavailable = false
        lastSavedState = nil
        incrementalBM25 = ManuscriptIndex.IncrementalBM25Index()

        let workspace = makeFreshState(now: now)
        self.state = workspace
        self.revision &+= 1
        try? saveNow()
    }

    /// 整段替换正文后重置同步偏移、锚点、文风报告与增量 BM25 索引。
    func resetSyncAfterBodyReplace() {
        CommitCoordinator.cancelPendingSync(projectID: projectID)
        incrementalBM25 = ManuscriptIndex.IncrementalBM25Index()
        updateStyleLint(nil)
        guard var workspace = state else { return }
        workspace.anchorIndex = AnchorIndex()
        workspace.syncedManuscriptUTF16Offset = 0
        workspace.pendingSyncNodeIDs = []
        noteUpdated(workspace)
    }

    /// 清空全书状态时重置叙事状态与磁盘目录。
    func resetForBookClear(now: Date = Date()) {
        NarrativeStore.advanceWriteToken(for: projectID)
        CommitCoordinator.cancelPendingSync(projectID: projectID)
        saveChannel.invalidateAndReset()
        incrementalBM25 = ManuscriptIndex.IncrementalBM25Index()
        try? fileStore.narrative.resetWorkspace(projectID: projectID)
        isCorrupted = false
        isKeyUnavailable = false
        lastSavedState = nil
        state = NarrativeState(storyGraph: StoryGraph.makeInitial(now: now))
        revision &+= 1
    }

    /// 覆盖导入后丢弃旧内存状态并从磁盘重新加载。
    func reloadAfterImport(using store: FileStore) {
        saveChannel.invalidateAndReset()
        NarrativeStore.advanceWriteToken(for: projectID)
        isCorrupted = false
        isKeyUnavailable = false
        incrementalBM25 = ManuscriptIndex.IncrementalBM25Index()
        loadFromDisk(using: store)
        revision &+= 1
    }

    // MARK: - 持久化

    func scheduleSave() {
        guard !isReadOnlyProvider(), !isWriteBlocked, !isSavesQuiescedProvider(), state != nil else { return }
        saveChannel.schedule { [weak self] in
            self?.flushSave()
        }
    }

    func saveNow() throws {
        guard !isReadOnlyProvider(), !isWriteBlocked, !isSavesQuiescedProvider(), let state else { return }
        let hadInFlight = saveChannel.isInFlight
        NarrativeStore.advanceWriteToken(for: projectID)
        saveChannel.invalidateAndReset()
        do {
            try fileStore.narrative.saveWorkspace(
                state,
                previous: hadInFlight ? nil : lastSavedState,
                projectID: projectID
            )
            lastSavedState = state
        } catch {
            if hadInFlight {
                lastSavedState = nil
            }
            throw error
        }
    }

    func saveNowAndWait() async {
        guard !isReadOnlyProvider(), !isWriteBlocked, !isSavesQuiescedProvider(), state != nil else { return }
        lastSaveFailed = false
        flushSave()
        while saveChannel.isInFlight || saveChannel.queued != nil {
            await saveChannel.waitForCompletion()
            if lastSaveFailed { break }
            if !saveChannel.isInFlight, saveChannel.queued != nil {
                flushSave()
            }
        }
    }

    func flushSave(bypassQuiesce: Bool = false) {
        guard !isReadOnlyProvider(), !isWriteBlocked, (!isSavesQuiescedProvider() || bypassQuiesce), let snapshot = state else {
            return
        }
        saveChannel.cancelDebounce()

        guard !saveChannel.isInFlight else {
            saveChannel.enqueue()
            return
        }
        guard !snapshot.hasSameRevision(as: lastSavedState) else {
            saveChannel.resumeWaiters()
            return
        }

        let previous = lastSavedState
        let projectID = self.projectID
        let fileStore = self.fileStore
        let generation = saveGenerationProvider()
        let narrativeGen = saveChannel.beginInFlight()
        let writeToken = NarrativeStore.currentWriteToken(for: projectID)

        Task { [weak self] in
            let writeError: Error?
            do {
                try await ProjectPersistenceRuntime.runtime(for: projectID).performIO {
                    try fileStore.narrative.saveWorkspace(
                        snapshot,
                        previous: previous,
                        projectID: projectID,
                        expectedWriteToken: writeToken
                    )
                }
                writeError = nil
            } catch {
                writeError = error
            }
            self?.finishSave(
                snapshot: snapshot,
                error: writeError,
                generation: generation,
                narrativeGeneration: narrativeGen
            )
        }
    }

    // MARK: - 内部辅助

    private func loadFromDisk(using store: FileStore) {
        let loadState = store.narrative.loadWorkspaceState(projectID: projectID)
        let styleLint: StyleLintReport?
        switch loadState {
        case .corrupted, .keyUnavailable:
            styleLint = nil
        case .loaded, .missing:
            styleLint = store.narrative.loadStyleLint(projectID: projectID)
        }
        applyLoadState(loadState, styleLint: styleLint)
    }

    private func applyLoadState(_ loadState: NarrativeStore.LoadState, styleLint: StyleLintReport?) {
        switch loadState {
        case .loaded(let workspace):
            state = workspace
            lastSavedState = workspace
            latestStyleLint = styleLint
            isCorrupted = false
            isKeyUnavailable = false
        case .corrupted:
            state = nil
            lastSavedState = nil
            latestStyleLint = nil
            isCorrupted = true
            isKeyUnavailable = false
        case .keyUnavailable:
            state = nil
            lastSavedState = nil
            latestStyleLint = nil
            isCorrupted = false
            isKeyUnavailable = true
        case .missing:
            state = nil
            lastSavedState = nil
            latestStyleLint = styleLint
            isCorrupted = false
            isKeyUnavailable = false
        }
    }

    private func makeFreshState(now: Date = Date()) -> NarrativeState {
        var workspace = NarrativeState(
            storyGraph: StoryGraph.makeInitial(now: now),
            preservedStyle: StyleDistillation(),
            hasLiveLedgers: true
        )
        _ = try? workspace.synchronizeMaterializedHead()
        return workspace
    }

    private func finishSave(
        snapshot: NarrativeState,
        error: Error?,
        generation: Int,
        narrativeGeneration: Int
    ) {
        guard saveGenerationProvider() == generation,
              saveChannel.generation == narrativeGeneration
        else { return }
        lastSaveFailed = error != nil
        saveChannel.endInFlight()
        if let error {
            saveChannel.clearQueued()
            onSaveError?("叙事状态保存失败：\(error.localizedDescription)")
            return
        }
        lastSavedState = snapshot
        if !isSavesQuiescedProvider(), saveChannel.takeFlag() {
            flushSave()
        }
    }
}
