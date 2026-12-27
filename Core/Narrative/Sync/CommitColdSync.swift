import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation

extension NarrativeSyncPipeline {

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

    @discardableResult
    static func flushPendingSyncs(
        session: ProjectSession,
        store: AppStore,
        maxCount: Int = 5
    ) async throws -> Int {
        guard maxCount > 0 else { return 0 }
        let context = try WorldRequestContext.makeForNarrativeSync(store: store)
        let pipeline = NarrativeSyncPipeline(session: session, context: context)
        return try await ProjectPersistenceRuntime.withLock(projectID: pipeline.projectID) {
            try await pipeline.performFlushPendingSyncs(store: store, maxCount: maxCount)
        }
    }

    private func performFlushPendingSyncs(store: AppStore, maxCount: Int) async throws -> Int {
        var workspace = session.narrative.ensureState()
        let candidateIDs = Array(workspace.pendingSyncNodeIDs.prefix(maxCount))
        guard !candidateIDs.isEmpty else { return 0 }

        var syncedCount = 0
        for nodeID in candidateIDs {
            try Task.checkCancellation()
            workspace = session.narrative.ensureState()
            guard workspace.pendingSyncNodeIDs.contains(nodeID) else { continue }
            guard let node = workspace.storyGraph.nodes[nodeID] else {
                dequeuePendingNode(nodeID)
                continue
            }
            guard let slice = resolveExcerptSlice(for: node) else {
                dequeuePendingNode(nodeID)
                continue
            }
            try await applyIncrementalSync(
                nodeID: nodeID,
                excerpt: slice.excerpt,
                pageIndex: slice.pageIndex,
                baseUTF16Offset: slice.baseUTF16Offset,
                store: store
            )
            syncedCount += 1
        }

        await PyramidConsolidator.consolidatePyramidIfNeeded(
            context: context,
            session: session
        )
        return syncedCount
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
            guard ProjectPersistenceRuntime.isCurrentCommitGeneration(
                job.commitGeneration,
                for: job.projectID
            ) else { return }
            await ProjectPersistenceRuntime.scheduleDebouncedTask(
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
              ProjectPersistenceRuntime.isCurrentCommitGeneration(job.commitGeneration, for: job.projectID)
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

        let pipeline = NarrativeSyncPipeline(
            session: job.session,
            context: context,
            commitGeneration: job.commitGeneration
        )
        do {
            try await ProjectPersistenceRuntime.withLock(projectID: job.projectID) {
                await pipeline.processColdSyncQueue(job)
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

    private func processColdSyncQueue(_ job: ColdSyncJob) async {
        do {
            let queuedIDs = session.narrative.state?.pendingSyncNodeIDs ?? []
            let targets = queuedIDs.contains(job.nodeID) ? queuedIDs : (queuedIDs + [job.nodeID])
            for targetID in targets {
                try Task.checkCancellation()
                guard isCommitGenerationValid() else { return }
                guard let currentWorkspace = session.narrative.state,
                      let targetNode = currentWorkspace.storyGraph.nodes[targetID]
                else {
                    dequeuePendingNode(targetID)
                    continue
                }
                if targetID == job.nodeID {
                    try await applyIncrementalSync(
                        nodeID: targetID,
                        excerpt: job.excerpt,
                        pageIndex: job.pageIndex,
                        baseUTF16Offset: job.baseUTF16Offset,
                        store: job.store
                    )
                    continue
                }
                guard let slice = resolveExcerptSlice(for: targetNode) else {
                    dequeuePendingNode(targetID)
                    continue
                }
                try await applyIncrementalSync(
                    nodeID: targetID,
                    excerpt: slice.excerpt,
                    pageIndex: slice.pageIndex,
                    baseUTF16Offset: slice.baseUTF16Offset,
                    store: job.store
                )
            }
            guard isCommitGenerationValid() else { return }
            await PyramidConsolidator.consolidatePyramidIfNeeded(
                context: context,
                session: session
            )
        } catch {
            guard !Task.isCancelled, !error.isLLMCancellation else { return }
            job.store.feedback.showToast("后台世界更新失败，可稍后在世界核查中重试")
        }
    }

    private func applyIncrementalSync(
        nodeID: String,
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        store: AppStore
    ) async throws {
        guard let outcome = try await applyIncrementalCommit(
            nodeID: nodeID,
            excerpt: excerpt,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset
        ) else { return }
        applyAutoScenePruningIfNeeded(
            for: outcome.node,
            transition: outcome.extraction.sceneTransition,
            baseUTF16Offset: baseUTF16Offset,
            store: store
        )
    }

    private func applyAutoScenePruningIfNeeded(
        for targetNode: PlotNode,
        transition: SceneTransitionSignal?,
        baseUTF16Offset: Int,
        store: AppStore
    ) {
        guard store.settings.autoSceneContextPruning,
              let transition,
              transition.shouldAutoPrune
        else {
            return
        }
        var didPrune = false
        if baseUTF16Offset > (session.sceneBoundaryOffset ?? 0) {
            session.setSceneBoundaryOffset(baseUTF16Offset)
            didPrune = true
        }
        if let sourceMessageID = targetNode.sourceMessageID,
           session.conversation.autoPruneMessagesBefore(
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

    private func resolveExcerptSlice(
        for node: PlotNode
    ) -> (excerpt: String, pageIndex: Int, baseUTF16Offset: Int)? {
        guard let anchor = node.manuscriptAnchor else { return nil }
        if session.canReadByPage,
           let pageText = session.bodyPage(anchor.pageIndex),
           !pageText.isEmpty {
            let pageBase = session.pageStartOffset(for: anchor.pageIndex)
            if let span = Self.safeUTF16Substring(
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

        if let span = Self.safeUTF16Substring(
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

    private func dequeuePendingNode(_ nodeID: String) {
        guard var workspace = session.narrative.state else { return }
        let before = workspace.pendingSyncNodeIDs.count
        workspace.pendingSyncNodeIDs.removeAll { $0 == nodeID }
        if workspace.pendingSyncNodeIDs.count != before {
            session.narrative.noteUpdated(workspace)
        }
    }
}
