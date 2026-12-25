import Foundation
import CoreNarrativeKit

/// `ProjectSession` 面向叙事能力的轻量转发层，实际状态与落盘均由 `NarrativeCoordinator` 承载。
extension ProjectSession {

    typealias StoryRollbackSnapshot = NarrativeCoordinator.StoryRollbackSnapshot

    var narrativeState: NarrativeState? {
        get { narrative.state }
        set { narrative.state = newValue }
    }

    var narrativeRevision: Int {
        get { narrative.revision }
        set { narrative.revision = newValue }
    }

    var isNarrativeCorrupted: Bool {
        get { narrative.isCorrupted }
        set { narrative.isCorrupted = newValue }
    }

    var hasUnsavedNarrativeState: Bool { narrative.hasUnsavedState }
    var hasPendingNarrativeSave: Bool { narrative.hasPendingSave }
    var styleTemplate: String { narrative.styleTemplate }

    @discardableResult
    func ensureNarrativeState() -> NarrativeState { narrative.ensureState() }

    func resetCorruptedNarrativeState(now: Date = Date()) { narrative.resetCorruptedState(now: now) }
    func resetNarrativeSyncAfterBodyReplace() { narrative.resetSyncAfterBodyReplace() }

    func noteNarrativeStateUpdated(
        _ workspace: NarrativeState,
        persistSynchronously: Bool = false
    ) {
        narrative.noteUpdated(workspace, persistSynchronously: persistSynchronously)
    }

    @discardableResult
    func commitNarrativeDelta(
        _ delta: PlotNodeDelta,
        summary: String
    ) throws -> NarrativeSnapshot {
        try narrative.commitDelta(delta, summary: summary)
    }

    func setActivePOVCharacter(_ entityID: String?) { narrative.setActivePOVCharacter(entityID) }

    func addPlotBeat(summary: String, parentID: String? = nil) throws {
        try narrative.addPlotBeat(summary: summary, parentID: parentID)
    }

    func saveEntityPage(_ page: EntityPage, isReplacement: Bool = true) {
        narrative.saveEntityPage(page, isReplacement: isReplacement)
    }

    func deleteEntityPage(id: String) { narrative.deleteEntityPage(id: id) }

    @discardableResult
    func pruneStoryNodes(
        forMessageIDs messageIDs: Set<String>,
        removedUserContents: [String] = []
    ) -> StoryRollbackSnapshot? {
        narrative.pruneStoryNodes(
            forMessageIDs: messageIDs,
            removedUserContents: removedUserContents
        )
    }

    func restoreStoryRollback(_ snapshot: StoryRollbackSnapshot) {
        narrative.restoreStoryRollback(snapshot)
    }

    func cachedBM25Index() -> ManuscriptIndex.IncrementalBM25Index { narrative.incrementalBM25 }
    func storeBM25Index(_ index: ManuscriptIndex.IncrementalBM25Index) { narrative.incrementalBM25 = index }
    func narrativeDomainTerms() -> Set<String> { narrative.domainTerms() }
    func updateStyleTemplate(_ value: String) { narrative.updateStyleTemplate(value) }
    func invalidateReFoldBoundary(fromTurnIndex turnIndex: Int) {
        narrative.invalidateReFoldBoundary(fromTurnIndex: turnIndex)
    }

    func scheduleNarrativeStateSave() { narrative.scheduleSave() }
    func saveNarrativeStateNow() throws { try narrative.saveNow() }
    func saveNarrativeStateAndWait() async { await narrative.saveNowAndWait() }
    func flushNarrativeStateSave(bypassQuiesce: Bool = false) {
        narrative.flushSave(bypassQuiesce: bypassQuiesce)
    }

    /// 跨线程分页读取正文切片（优先逐页加载加密分页），供 BM25 索引与正文检索复用。
    nonisolated static func loadManuscriptPages(
        projectID: String,
        canReadByPage: Bool,
        bodyPageCount: Int,
        fileStore: FileStore,
        fallbackManuscript: String?,
        forceFallbackText: Bool = false
    ) -> [String] {
        if !forceFallbackText, canReadByPage, bodyPageCount > 0 {
            return (0..<bodyPageCount).compactMap { fileStore.loadBodyPage(projectID, index: $0) }
        }
        let source = fallbackManuscript ?? ""
        guard !source.isEmpty else { return [] }
        let ns = source as NSString
        return FileStore.pageRanges(source).map { ns.substring(with: $0) }
    }

    /// 跨线程增量同步 BM25F 索引，支持取消检查。
    nonisolated static func syncBM25Index(
        _ base: ManuscriptIndex.IncrementalBM25Index,
        projectID: String,
        canReadByPage: Bool,
        bodyPageCount: Int,
        fileStore: FileStore,
        fallbackManuscript: String?,
        forceFallbackText: Bool = false,
        domainTerms: Set<String> = []
    ) throws -> ManuscriptIndex.IncrementalBM25Index {
        var index = base
        try Task.checkCancellation()
        let pages = loadManuscriptPages(
            projectID: projectID,
            canReadByPage: canReadByPage,
            bodyPageCount: bodyPageCount,
            fileStore: fileStore,
            fallbackManuscript: fallbackManuscript,
            forceFallbackText: forceFallbackText
        )
        var offset = 0
        for (pageIndex, page) in pages.enumerated() {
            try Task.checkCancellation()
            _ = index.updatePage(
                index: pageIndex,
                text: page,
                utf16Start: offset,
                domainTerms: domainTerms
            )
            offset += (page as NSString).length
        }
        index.removePages(from: pages.count)
        return index
    }
}
