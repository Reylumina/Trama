import CoreModelKit
import CoreTextKit
import Foundation
import CoreNarrativeKit

extension NarrativeSyncPipeline {

    /// 一次冷同步任务的全部输入，避免多层静态函数重复透传参数。
    private struct ColdSyncJob: Sendable {
        let excerpt: String
        let nodeID: String
        let pageIndex: Int
        let baseUTF16Offset: Int
        let session: ProjectSession
        let store: AppStore
        let projectID: String
        let commitGeneration: UInt64
    }

    // MARK: - 手动补抽待同步队列

    /// 手动或定期补抽待同步队列中的采纳节拍，成功后自动清理队列并按需滚动合并金字塔摘要。
    @discardableResult
    static func flushPendingSyncs(
        session: ProjectSession,
        store: AppStore,
        maxCount: Int = 5
    ) async throws -> Int {
        guard maxCount > 0 else { return 0 }
        let context = try WorldRequestContext.makeForNarrativeSync(store: store)
        return try await NarrativeSyncGate.shared.withLock(projectID: session.project.id) {
            var workspace = session.narrative.ensureState()
            let candidateIDs = Array(workspace.pendingSyncNodeIDs.prefix(maxCount))
            guard !candidateIDs.isEmpty else { return 0 }

            var syncedCount = 0
            for nodeID in candidateIDs {
                try Task.checkCancellation()
                workspace = session.narrative.ensureState()
                guard workspace.pendingSyncNodeIDs.contains(nodeID) else { continue }
                guard let node = workspace.storyGraph.nodes[nodeID] else {
                    dequeuePendingNode(nodeID, in: session)
                    continue
                }
                guard let slice = resolveExcerptSlice(for: node, session: session) else {
                    dequeuePendingNode(nodeID, in: session)
                    continue
                }
                try await applyIncrementalSync(
                    nodeID: nodeID,
                    excerpt: slice.excerpt,
                    pageIndex: slice.pageIndex,
                    baseUTF16Offset: slice.baseUTF16Offset,
                    context: context,
                    session: session,
                    store: store,
                    commitGeneration: nil
                )
                syncedCount += 1
            }

            await PyramidConsolidator.consolidatePyramidIfNeeded(
                context: context,
                session: session
            )
            return syncedCount
        }
    }

    // MARK: - 后台冷同步

    static func scheduleColdDeltaSync(
        excerpt: String,
        nodeID: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        session: ProjectSession,
        store: AppStore,
        commitGeneration: UInt64
    ) {
        let job = ColdSyncJob(
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            session: session,
            store: store,
            projectID: session.project.id,
            commitGeneration: commitGeneration
        )
        Task { @MainActor in
            await NarrativeSyncGate.shared.scheduleDebouncedTask(
                projectID: job.projectID,
                delay: NarrativeConfig.Sync.debounceInterval,
                backgroundTaskName: "NarrativeCommitSync"
            ) {
                await runColdSyncJob(job)
            }
        }
    }

    private static func runColdSyncJob(_ job: ColdSyncJob) async {
        guard !Task.isCancelled,
              NarrativeSyncGate.isCurrentCommitGeneration(job.commitGeneration, for: job.projectID)
        else { return }

        let context: WorldRequestContext
        do {
            context = try WorldRequestContext.makeForNarrativeSync(store: job.store)
        } catch {
            logFailure(
                error,
                mode: .incrementalCommit,
                stage: "构建同步上下文",
                projectID: job.projectID
            )
            return
        }

        do {
            try await NarrativeSyncGate.shared.withLock(projectID: job.projectID) {
                await processColdSyncQueue(job, context: context)
            }
        } catch {
            logFailure(
                error,
                mode: .incrementalCommit,
                stage: "等待同步门控",
                projectID: job.projectID
            )
        }
    }

    private static func processColdSyncQueue(
        _ job: ColdSyncJob,
        context: WorldRequestContext
    ) async {
        do {
            // 按入队顺序清空待同步队列，防止连续采纳 A -> B 时取消 A 导致 A 被永久跳过。
            let queuedIDs = job.session.narrative.state?.pendingSyncNodeIDs ?? []
            let targets = queuedIDs.contains(job.nodeID) ? queuedIDs : (queuedIDs + [job.nodeID])
            for targetID in targets {
                try Task.checkCancellation()
                guard NarrativeSyncGate.isCurrentCommitGeneration(
                    job.commitGeneration,
                    for: job.projectID
                ) else { return }
                guard let currentWorkspace = job.session.narrative.state,
                      let targetNode = currentWorkspace.storyGraph.nodes[targetID]
                else {
                    dequeuePendingNode(targetID, in: job.session)
                    continue
                }
                if targetID == job.nodeID {
                    try await applyIncrementalSync(
                        nodeID: targetID,
                        excerpt: job.excerpt,
                        pageIndex: job.pageIndex,
                        baseUTF16Offset: job.baseUTF16Offset,
                        context: context,
                        session: job.session,
                        store: job.store,
                        commitGeneration: job.commitGeneration
                    )
                    continue
                }
                guard let slice = resolveExcerptSlice(for: targetNode, session: job.session) else {
                    dequeuePendingNode(targetID, in: job.session)
                    continue
                }
                try await applyIncrementalSync(
                    nodeID: targetID,
                    excerpt: slice.excerpt,
                    pageIndex: slice.pageIndex,
                    baseUTF16Offset: slice.baseUTF16Offset,
                    context: context,
                    session: job.session,
                    store: job.store,
                    commitGeneration: job.commitGeneration
                )
            }
            guard NarrativeSyncGate.isCurrentCommitGeneration(
                job.commitGeneration,
                for: job.projectID
            ) else { return }
            await PyramidConsolidator.consolidatePyramidIfNeeded(
                context: context,
                session: job.session
            )
        } catch {
            guard !Task.isCancelled, !error.isLLMCancellation else { return }
            job.store.feedback.showToast("后台世界更新失败，可稍后在世界核查中重试")
        }
    }

    private static func applyIncrementalSync(
        nodeID: String,
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        context: WorldRequestContext,
        session: ProjectSession,
        store: AppStore,
        commitGeneration: UInt64?
    ) async throws {
        guard let outcome = try await applyIncrementalCommit(
            nodeID: nodeID,
            excerpt: excerpt,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            context: context,
            session: session,
            commitGeneration: commitGeneration
        ) else { return }
        applyAutoScenePruningIfNeeded(
            for: outcome.node,
            transition: outcome.extraction.sceneTransition,
            baseUTF16Offset: baseUTF16Offset,
            session: session,
            store: store
        )
    }

    private static func applyAutoScenePruningIfNeeded(
        for targetNode: PlotNode,
        transition: SceneTransitionSignal?,
        baseUTF16Offset: Int,
        session: ProjectSession,
        store: AppStore
    ) {
        guard store.settings.autoSceneContextPruning,
              let transition,
              transition.shouldAutoPrune
        else {
            return
        }
        var didPrune = false
        if baseUTF16Offset > (session.payload.sceneBoundaryOffset ?? 0) {
            session.setSceneBoundaryOffset(baseUTF16Offset)
            didPrune = true
        }
        if let sourceMessageID = targetNode.sourceMessageID,
           session.autoPruneMessagesBefore(
               messageID: sourceMessageID,
               bridgeSummary: transition.formattedBridge
           ) > 0 {
            didPrune = true
        }
        if didPrune {
            store.feedback.showToast("检测到换场，已自动收起前场上下文")
        }
    }

    private static func safeUTF16Substring(
        in text: String,
        location: Int,
        length: Int
    ) -> String? {
        let nsText = text as NSString
        guard location >= 0, length > 0, length <= nsText.length - location else {
            return nil
        }
        let span = nsText.substring(with: NSRange(location: location, length: length))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return span.isEmpty ? nil : span
    }

    private static func resolveExcerptSlice(
        for node: PlotNode,
        session: ProjectSession
    ) -> (excerpt: String, pageIndex: Int, baseUTF16Offset: Int)? {
        guard let anchor = node.manuscriptAnchor else { return nil }
        if session.canReadByPage,
           let pageText = session.bodyPage(anchor.pageIndex),
           !pageText.isEmpty {
            let pageBase = session.pageStartOffset(for: anchor.pageIndex)
            if let span = safeUTF16Substring(
                in: pageText,
                location: anchor.utf16Start - pageBase,
                length: anchor.utf16Length
            ), span.count >= 10 {
                return (String(span.prefix(6_000)), anchor.pageIndex, anchor.utf16Start)
            }
            let cleanPage = pageText.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanPage.count >= 10 {
                return (String(cleanPage.prefix(6_000)), anchor.pageIndex, pageBase)
            }
        }

        if let span = safeUTF16Substring(
            in: session.manuscript,
            location: anchor.utf16Start,
            length: anchor.utf16Length
        ), span.count >= 10 {
            return (String(span.prefix(6_000)), anchor.pageIndex, anchor.utf16Start)
        }

        let quote = anchor.quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard quote.count >= 10 else { return nil }
        return (String(quote.prefix(6_000)), anchor.pageIndex, anchor.utf16Start)
    }

    private static func dequeuePendingNode(_ nodeID: String, in session: ProjectSession) {
        guard var workspace = session.narrative.state else { return }
        let before = workspace.pendingSyncNodeIDs.count
        workspace.pendingSyncNodeIDs.removeAll { $0 == nodeID }
        if workspace.pendingSyncNodeIDs.count != before {
            session.narrative.noteUpdated(workspace)
        }
    }
}
