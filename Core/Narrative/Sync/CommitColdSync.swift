import Foundation
import UIKit

extension CommitCoordinator {

    /// 手动或定期补抽待同步队列中的采纳节拍，成功后自动清理队列并按需滚动合并金字塔摘要。
    @discardableResult
    static func flushPendingSyncs(
        session: ProjectSession,
        store: AppStore,
        maxCount: Int = 5
    ) async throws -> Int {
        guard maxCount > 0 else { return 0 }
        guard let provider = store.narrativeSyncProvider else {
            throw LLMError.notConfigured
        }
        let client = try store.clientForNarrativeSync()
        return try await withProjectSyncLock(projectID: session.project.id) {
            var workspace = session.ensureNarrativeState()
            let candidateIDs = Array(workspace.pendingSyncNodeIDs.prefix(maxCount))
            guard !candidateIDs.isEmpty else { return 0 }

            var syncedCount = 0
            for nodeID in candidateIDs {
                try Task.checkCancellation()
                workspace = session.ensureNarrativeState()
                guard workspace.pendingSyncNodeIDs.contains(nodeID) else { continue }
                guard let node = workspace.storyGraph.nodes[nodeID] else {
                    dequeuePendingNode(nodeID, in: session)
                    continue
                }
                guard let slice = resolveExcerptSlice(for: node, session: session) else {
                    dequeuePendingNode(nodeID, in: session)
                    continue
                }

                try await extractAndApplyDelta(
                    nodeID: nodeID,
                    excerpt: slice.excerpt,
                    pageIndex: slice.pageIndex,
                    baseUTF16Offset: slice.baseUTF16Offset,
                    client: client,
                    provider: provider,
                    session: session,
                    store: store
                )
                syncedCount += 1
            }

            await consolidatePyramidIfNeeded(
                client: client,
                provider: provider,
                session: session
            )
            return syncedCount
        }
    }

    // MARK: - 后台冷同步

    private final class BackgroundTaskGuard: @unchecked Sendable {
        private var identifier: UIBackgroundTaskIdentifier = .invalid

        @MainActor
        func begin(name: String, onExpire: @escaping @MainActor () -> Void) {
            identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
                MainActor.assumeIsolated {
                    onExpire()
                    self.end()
                }
            }
        }

        @MainActor
        func end() {
            let remaining = identifier
            identifier = .invalid
            if remaining != .invalid {
                UIApplication.shared.endBackgroundTask(remaining)
            }
        }
    }

    static func scheduleColdDeltaSync(
        excerpt: String,
        nodeID: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        session: ProjectSession,
        store: AppStore
    ) {
        let projectID = session.project.id
        cancelPendingSync(projectID: projectID)
        let taskToken = UUID()

        let task = Task { @MainActor in
            let guardBox = BackgroundTaskGuard()
            guardBox.begin(name: "NarrativeCommitSync") {
                if syncTasks[projectID]?.token == taskToken {
                    cancelPendingSync(projectID: projectID)
                }
            }
            defer {
                guardBox.end()
                if syncTasks[projectID]?.token == taskToken {
                    syncTasks[projectID] = nil
                }
            }

            try? await Task.sleep(for: NarrativeConfig.Sync.debounceInterval)
            guard !Task.isCancelled else { return }
            guard let provider = store.narrativeSyncProvider,
                  let client = try? store.clientForNarrativeSync()
            else {
                return
            }

            await withProjectSyncLock(projectID: projectID) {
                guard !Task.isCancelled else { return }
                await processColdSyncQueue(
                    triggerNodeID: nodeID,
                    excerpt: excerpt,
                    pageIndex: pageIndex,
                    baseUTF16Offset: baseUTF16Offset,
                    client: client,
                    provider: provider,
                    session: session,
                    store: store
                )
            }
        }
        syncTasks[projectID] = (token: taskToken, task: task)
    }

    private static func processColdSyncQueue(
        triggerNodeID: String,
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        client: any LLMClient,
        provider: ProviderSetting,
        session: ProjectSession,
        store: AppStore
    ) async {
        do {
            // 按入队顺序清空待同步队列，防止连续采纳 A -> B 时取消 A 导致 A 被永久跳过。
            let queuedIDs = session.narrativeState?.pendingSyncNodeIDs ?? []
            let targets = queuedIDs.contains(triggerNodeID) ? queuedIDs : (queuedIDs + [triggerNodeID])
            for targetID in targets {
                try Task.checkCancellation()
                guard let currentWorkspace = session.narrativeState,
                      let targetNode = currentWorkspace.storyGraph.nodes[targetID]
                else {
                    dequeuePendingNode(targetID, in: session)
                    continue
                }
                if targetID == triggerNodeID {
                    try await extractAndApplyDelta(
                        nodeID: targetID,
                        excerpt: excerpt,
                        pageIndex: pageIndex,
                        baseUTF16Offset: baseUTF16Offset,
                        client: client,
                        provider: provider,
                        session: session,
                        store: store
                    )
                    continue
                }
                guard let slice = resolveExcerptSlice(for: targetNode, session: session) else {
                    dequeuePendingNode(targetID, in: session)
                    continue
                }
                try await extractAndApplyDelta(
                    nodeID: targetID,
                    excerpt: slice.excerpt,
                    pageIndex: slice.pageIndex,
                    baseUTF16Offset: slice.baseUTF16Offset,
                    client: client,
                    provider: provider,
                    session: session,
                    store: store
                )
            }
            await consolidatePyramidIfNeeded(
                client: client,
                provider: provider,
                session: session
            )
        } catch {
            guard !Task.isCancelled, !error.isLLMCancellation else { return }
            store.toast = "后台世界更新失败，可稍后在世界核查中重试"
        }
    }

    private static func extractAndApplyDelta(
        nodeID: String,
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        client: any LLMClient,
        provider: ProviderSetting,
        session: ProjectSession,
        store: AppStore? = nil
    ) async throws {
        guard let currentWorkspace = session.narrativeState,
              currentWorkspace.storyGraph.nodes[nodeID] != nil
        else {
            return
        }
        let beforeSnapshot = currentWorkspace.extractionSnapshot()
        let leadingContext = resolveLeadingContext(
            beforeUTF16: baseUTF16Offset,
            pageIndex: pageIndex,
            session: session,
            maxUTF16: NarrativeConfig.Sync.leadingContextUTF16
        )

        let extractionPayload = DeltaExtractor.buildExtractionPayload(
            excerpt: excerpt,
            leadingContext: leadingContext,
            knownEntities: beforeSnapshot.knownEntities,
            existingFactsByEntity: beforeSnapshot.factsByEntity,
            existingBeliefsByCharacter: beforeSnapshot.beliefsByCharacter,
            activeThreads: beforeSnapshot.activeThreads,
            activeEvents: beforeSnapshot.activeEvents,
            recentResolvedEvents: beforeSnapshot.recentResolvedEvents
        )
        let request = LLMRequest(
            model: provider.resolvedModel,
            messages: extractionPayload.messages,
            stream: false,
            temperature: deltaExtractionTemperature,
            maxTokens: max(provider.maxTokens, NarrativeConfig.Sync.stageMaxTokens),
            thinkingIntent: .disabled,
            failOnLength: true
        )

        let raw = try await client.complete(request)
        try Task.checkCancellation()

        guard var latestWorkspace = session.narrativeState,
              var targetNode = latestWorkspace.storyGraph.nodes[nodeID]
        else {
            return
        }
        let latestSnapshot = latestWorkspace.extractionSnapshot()
        let extraction = try DeltaExtractor.parseDelta(
            from: raw,
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            knownEntities: latestSnapshot.knownEntities,
            existingFactsByEntity: latestSnapshot.factsByEntity,
            existingBeliefsByCharacter: latestSnapshot.beliefsByCharacter,
            activeEvents: latestSnapshot.activeEvents,
            idMapping: extractionPayload.mapping
        )

        var updatedDelta = extraction.delta
        if updatedDelta.pyramidPatch == nil {
            updatedDelta.pyramidPatch = targetNode.delta.pyramidPatch
        } else if updatedDelta.pyramidPatch?.anchorIndexVersion == nil {
            updatedDelta.pyramidPatch?.anchorIndexVersion = targetNode.delta.pyramidPatch?.anchorIndexVersion
        }
        targetNode.delta = updatedDelta
        latestWorkspace.storyGraph.nodes[nodeID] = targetNode
        latestWorkspace.applyLedgerDelta(updatedDelta, sourceNodeID: nodeID)
        latestWorkspace.pendingSyncNodeIDs.removeAll { $0 == nodeID }
        latestWorkspace.syncedManuscriptUTF16Offset = max(
            latestWorkspace.syncedManuscriptUTF16Offset,
            baseUTF16Offset + (excerpt as NSString).length
        )
        session.noteNarrativeStateUpdated(latestWorkspace)

        applyAutoScenePruningIfNeeded(
            for: targetNode,
            transition: extraction.sceneTransition,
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
        store: AppStore?
    ) {
        guard let store,
              store.settings.autoSceneContextPruning,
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
            store.toast = "检测到换场，已自动收起前场上下文"
        }
    }

    static func consolidatePyramidIfNeeded(
        client: any LLMClient,
        provider: ProviderSetting,
        session: ProjectSession
    ) async {
        guard var workspace = session.narrativeState else { return }

        let sceneCards = PyramidConsolidator.pendingSceneCardsForRollup(in: workspace.pyramid)
        if !sceneCards.isEmpty {
            let summary = await rollupSummary(
                items: sceneCards,
                messages: PyramidConsolidator.buildSceneRollupMessages(cards: sceneCards),
                fallbackMaxChars: 120,
                client: client,
                provider: provider
            )
            guard !Task.isCancelled, var latest = session.narrativeState else { return }
            if Array(latest.pyramid.recentSceneCards.prefix(sceneCards.count)) == sceneCards {
                PyramidConsolidator.applySceneRollup(
                    summary: summary,
                    consumedCount: sceneCards.count,
                    to: &latest.pyramid
                )
                session.noteNarrativeStateUpdated(latest)
                workspace = latest
            }
        }

        let plotlines = PyramidConsolidator.pendingPlotlinesForRollup(in: workspace.pyramid)
        if !plotlines.isEmpty {
            let summary = await rollupSummary(
                items: plotlines,
                messages: PyramidConsolidator.buildVolumeRollupMessages(plotlines: plotlines),
                fallbackMaxChars: 150,
                client: client,
                provider: provider
            )
            guard !Task.isCancelled, var latest = session.narrativeState else { return }
            if Array(latest.pyramid.closedPlotlines.prefix(plotlines.count)) == plotlines {
                PyramidConsolidator.applyVolumeRollup(
                    summary: summary,
                    consumedCount: plotlines.count,
                    to: &latest.pyramid
                )
                session.noteNarrativeStateUpdated(latest)
            }
        }
    }

    private static func rollupSummary(
        items: [String],
        messages: [LLMMessage],
        fallbackMaxChars: Int,
        client: any LLMClient,
        provider: ProviderSetting
    ) async -> String {
        let request = LLMRequest(
            model: provider.resolvedModel,
            messages: messages,
            stream: false,
            temperature: deltaExtractionTemperature,
            maxTokens: min(max(provider.maxTokens, 512), 1_024),
            thinkingIntent: .disabled,
            failOnLength: false
        )
        if let raw = try? await client.complete(request) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                return clean
            }
        }
        return PyramidConsolidator.deterministicFallbackSummary(
            items,
            maxChars: fallbackMaxChars
        )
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

    private static func resolveLeadingContext(
        beforeUTF16: Int,
        pageIndex: Int,
        session: ProjectSession,
        maxUTF16: Int = 200
    ) -> String {
        guard beforeUTF16 > 0, maxUTF16 > 0 else { return "" }
        if session.canReadByPage,
           let paged = resolvePagedLeadingContext(
               beforeUTF16: beforeUTF16,
               pageIndex: pageIndex,
               session: session,
               maxUTF16: maxUTF16
           ) {
            return paged
        }
        let nsFull = session.manuscript as NSString
        guard nsFull.length > 0 else { return "" }
        let safeEnd = min(beforeUTF16, nsFull.length)
        let start = UTF16Boundary.alignBackward(max(0, safeEnd - maxUTF16), in: nsFull)
        return UTF16Boundary.safeSubstring(in: nsFull, start: start, end: safeEnd)
    }

    private static func resolvePagedLeadingContext(
        beforeUTF16: Int,
        pageIndex: Int,
        session: ProjectSession,
        maxUTF16: Int
    ) -> String? {
        let pageBase = session.pageStartOffset(for: pageIndex)
        let localOffset = max(0, beforeUTF16 - pageBase)
        var collected = ""
        if localOffset < maxUTF16,
           pageIndex > 0,
           let prevPage = session.bodyPage(pageIndex - 1),
           !prevPage.isEmpty {
            collected += prevPage
        }
        if let currentPage = session.bodyPage(pageIndex), !currentPage.isEmpty {
            let nsCurr = currentPage as NSString
            let takeLen = min(nsCurr.length, localOffset)
            collected += nsCurr.substring(to: takeLen)
        }
        guard !collected.isEmpty else { return nil }
        let tail = PromptComposer.codePointTail(collected, limit: maxUTF16)
        if let nlIdx = tail.firstIndex(of: "\n"),
           tail.distance(from: tail.startIndex, to: nlIdx) <= 120 {
            let aligned = String(tail[tail.index(after: nlIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !aligned.isEmpty { return aligned }
        }
        return tail.trimmingCharacters(in: .whitespacesAndNewlines)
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
        guard var workspace = session.narrativeState else { return }
        let before = workspace.pendingSyncNodeIDs.count
        workspace.pendingSyncNodeIDs.removeAll { $0 == nodeID }
        if workspace.pendingSyncNodeIDs.count != before {
            session.noteNarrativeStateUpdated(workspace)
        }
    }

    static func compactLineSnippet(_ text: String, limit: Int) -> String {
        let singleLine = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        if singleLine.count <= limit {
            return singleLine
        }
        return String(singleLine.prefix(limit)) + "…"
    }
}
