import Foundation
import UIKit

/// 正文采纳落盘回执：绑定本次追加生成的剧情节点与退回基准，支持系统撤销/重做同步回滚时间线头与三账本现状。
struct NarrativeCommitReceipt {
    let projectID: String
    let previousHeadNodeID: String
    let committedNodeID: String
    let committedNode: PlotNode
    let previousAnchorIndex: AnchorIndex
    let previousSyncedOffset: Int
    let acceptedText: String
    let pageIndex: Int
    let baseUTF16Offset: Int
    let previousSceneBoundaryOffset: Int?
}

/// 写作台「采纳后落盘」协调器：
/// 仅在作者插入或追加正文后提交剧情节点并执行本地锚定、文风检查与后台增量抽取，
/// 未采纳气泡与候选变体不写入剧情图。
@MainActor
enum CommitCoordinator {

    static let deltaExtractionTemperature: Double = NarrativeConfig.Sync.deltaTemperature
    private static var syncTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    private static var lockedProjects: Set<String> = []
    private static var lockWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// 按书目串行化后台同步、手动补抽与全书同步，避免并发重复应用增量与双倍折叠金字塔。
    static func withProjectSyncLock<T>(
        projectID: String,
        _ operation: () async throws -> T
    ) async rethrows -> T {
        while lockedProjects.contains(projectID) {
            await withCheckedContinuation { continuation in
                lockWaiters[projectID, default: []].append(continuation)
            }
        }
        lockedProjects.insert(projectID)
        defer {
            lockedProjects.remove(projectID)
            if var waiters = lockWaiters[projectID], !waiters.isEmpty {
                let next = waiters.removeFirst()
                if waiters.isEmpty {
                    lockWaiters.removeValue(forKey: projectID)
                } else {
                    lockWaiters[projectID] = waiters
                }
                next.resume()
            }
        }
        return try await operation()
    }

    /// 采纳正文后的同步落盘主入口，并将符合条件的节拍登记至待同步队列按需后台提取。
    @discardableResult
    static func commitAcceptedProse(
        _ text: String,
        sourceMessageID: String?,
        insertionUTF16Offset: Int,
        session: ProjectSession,
        store: AppStore,
        persistSynchronously: Bool = false
    ) -> NarrativeCommitReceipt? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var workspace = session.ensureNarrativeState()
        let previousHeadID = workspace.storyGraph.headNodeID
        let stateBeforeCommit = workspace.currentState()
        let previousAnchorIndex = workspace.anchorIndex
        let previousSyncedOffset = workspace.syncedManuscriptUTF16Offset
        let knownEntities = stateBeforeCommit.entityPages.values.sorted { $0.id < $1.id }

        let pageSize = max(1, FileStore.bodyPageSize)
        let safeOffset = max(0, insertionUTF16Offset)
        let insertedUTF16Length = (text as NSString).length
        let totalUTF16Length = session.manuscriptUTF16Length
        let startPage = min(
            max(0, safeOffset / pageSize),
            max(0, max(0, totalUTF16Length - 1) / pageSize)
        )

        AnchorExtractor.appendPage(
            text,
            pageIndex: startPage,
            baseUTF16Offset: safeOffset,
            knownEntities: knownEntities,
            to: &workspace.anchorIndex
        )

        let leadingRange = (text as NSString).range(of: trimmed)
        let leadingUTF16 = leadingRange.location == NSNotFound ? 0 : leadingRange.location
        let lintReport = ProseStyleLinter.lint(
            trimmed,
            pageIndex: startPage,
            baseUTF16Offset: safeOffset + leadingUTF16
        )
        workspace.latestStyleLint = lintReport

        let nodeID = "commit_\(UUID().uuidString)"
        let anchor = TextSpanAnchor.make(
            pageIndex: startPage,
            utf16Start: safeOffset,
            utf16Length: insertedUTF16Length,
            quote: String(trimmed.prefix(80)),
            paragraphText: trimmed
        )
        let summarySnippet = compactLineSnippet(trimmed, limit: 32)
        let nodeDelta = PlotNodeDelta(
            pyramidPatch: NarrativePyramidPatch(anchorIndexVersion: workspace.anchorIndex.version)
        )
        let node = PlotNode(
            id: nodeID,
            parentID: previousHeadID,
            summary: summarySnippet.isEmpty ? "采纳正文" : "采纳正文：\(summarySnippet)",
            manuscriptAnchor: anchor,
            sourceMessageID: sourceMessageID,
            delta: nodeDelta
        )

        do {
            try workspace.storyGraph.appendNode(node)
            workspace.applyLedgerDelta(nodeDelta, sourceNodeID: nodeID)
        } catch {
            return nil
        }

        if trimmed.count >= NarrativeConfig.Sync.commitMinimumChars, !workspace.pendingSyncNodeIDs.contains(nodeID) {
            workspace.pendingSyncNodeIDs.append(nodeID)
        }

        session.noteNarrativeStateUpdated(
            workspace,
            persistSynchronously: persistSynchronously
        )

        let previousSceneBoundaryOffset = session.payload.sceneBoundaryOffset
        if store.settings.autoSceneContextPruning,
           hasExplicitSceneBreakPrefix(trimmed),
           safeOffset > (session.payload.sceneBoundaryOffset ?? 0) {
            session.setSceneBoundaryOffset(safeOffset)
        }

        let receipt = NarrativeCommitReceipt(
            projectID: session.project.id,
            previousHeadNodeID: previousHeadID,
            committedNodeID: nodeID,
            committedNode: node,
            previousAnchorIndex: previousAnchorIndex,
            previousSyncedOffset: previousSyncedOffset,
            acceptedText: text,
            pageIndex: startPage,
            baseUTF16Offset: safeOffset,
            previousSceneBoundaryOffset: previousSceneBoundaryOffset
        )

        if store.settings.sleepTimeStateSync, trimmed.count >= NarrativeConfig.Sync.commitMinimumChars {
            scheduleColdDeltaSync(
                excerpt: trimmed,
                nodeID: nodeID,
                pageIndex: startPage,
                baseUTF16Offset: safeOffset,
                session: session,
                store: store
            )
        }
        return receipt
    }

    /// 撤销对应采纳提交：取消后台同步、剪除该提交节点并重放状态（保留期间手动编辑的实体档案）。
    static func undoCommit(_ receipt: NarrativeCommitReceipt, session: ProjectSession) {
        cancelPendingSync(projectID: receipt.projectID)
        guard var workspace = session.narrativeState else { return }
        workspace.pendingSyncNodeIDs.removeAll { $0 == receipt.committedNodeID }
        _ = workspace.storyGraph.pruneSubtree { $0.id == receipt.committedNodeID }
        if workspace.storyGraph.nodes[receipt.previousHeadNodeID] != nil {
            workspace.storyGraph.headNodeID = receipt.previousHeadNodeID
        }
        workspace.realignLedgersToHead()
        workspace.anchorIndex = receipt.previousAnchorIndex
        workspace.syncedManuscriptUTF16Offset = min(
            workspace.syncedManuscriptUTF16Offset,
            receipt.previousSyncedOffset
        )
        session.setSceneBoundaryOffset(receipt.previousSceneBoundaryOffset)
        session.noteNarrativeStateUpdated(workspace)
    }

    /// 判断采纳正文首行是否带有显式换场或分章标记（零延迟本地边界识别）。
    static func hasExplicitSceneBreakPrefix(_ text: String) -> Bool {
        let firstLine = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        guard !firstLine.isEmpty else { return false }
        if firstLine == "***" || firstLine == "---" || firstLine == "===" || firstLine == "——" {
            return true
        }
        if firstLine.hasPrefix("# ") {
            return true
        }
        let chapterPattern = #"^(第[零一二三四五六七八九十百千万0-9]+[章节回幕卷部篇]|序章|楔子|尾声)"#
        return firstLine.range(of: chapterPattern, options: .regularExpression) != nil
    }

    /// 重做对应采纳提交：将已撤销的剧情节拍放回图谱、恢复机械锚点，并在增量尚未抽取时重新入队待同步。
    static func redoCommit(_ receipt: NarrativeCommitReceipt, session: ProjectSession) {
        guard var workspace = session.narrativeState else { return }
        do {
            let trimmed = receipt.acceptedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if workspace.storyGraph.nodes[receipt.committedNodeID] == nil {
                let restored = receipt.committedNode
                try workspace.storyGraph.appendNode(restored)
                workspace.applyLedgerDelta(restored.delta, sourceNodeID: restored.id)
                if restored.delta.factEvents.isEmpty,
                   restored.delta.episodicEvents.isEmpty,
                   restored.delta.threadEvents.isEmpty,
                   trimmed.count >= NarrativeConfig.Sync.commitMinimumChars,
                   !workspace.pendingSyncNodeIDs.contains(restored.id) {
                    workspace.pendingSyncNodeIDs.append(restored.id)
                }
            } else if let existing = workspace.storyGraph.nodes[receipt.committedNodeID] {
                workspace.storyGraph.headNodeID = existing.id
                workspace.realignLedgersToHead()
            }
            let knownEntities = workspace.currentState().entityPages.values.sorted { $0.id < $1.id }
            AnchorExtractor.appendPage(
                receipt.acceptedText,
                pageIndex: receipt.pageIndex,
                baseUTF16Offset: receipt.baseUTF16Offset,
                knownEntities: knownEntities,
                to: &workspace.anchorIndex
            )
            session.noteNarrativeStateUpdated(workspace)
        } catch {
            return
        }
    }

    static func cancelPendingSync(projectID: String) {
        syncTasks[projectID]?.task.cancel()
        syncTasks[projectID] = nil
    }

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

    /// 按需规划下一步 2-3 个剧情分支选项（不修改任何账本，仅返回候选方案供作者抉择）。
    static func suggestNextChoices(
        session: ProjectSession,
        store: AppStore,
        desiredCount: Int = 3,
        excludedTitles: [String] = [],
        preferredAxes: [StoryDirectionAxis] = []
    ) async throws -> [StoryChoice] {
        guard let provider = store.settings.activeProvider else {
            throw LLMError.notConfigured
        }
        let client = try store.clientForActiveProvider()
        let workspace = session.ensureNarrativeState()
        let state = workspace.currentState()
        let tailSource = session.readManuscriptTail(maxUTF16: 3_000)
        let tail = PromptComposer.codePointTail(tailSource, limit: 2_500)
        let enabledUniverses = store.settings.enabledUniverseEntries(
            for: session.payload.enabledUniverseEntryIDs
        )
        let recentUserIntents = session.payload.messages
            .filter { $0.role == .user }
            .suffix(2)
            .map(\.content)
        let planningContext = StoryPlanningContext(
            globalPreset: store.settings.globalPreset,
            skills: store.settings.skills,
            universes: enabledUniverses,
            povCharacterID: workspace.activePOVCharacterID,
            recentUserIntents: recentUserIntents,
            excludedTitles: excludedTitles,
            preferredAxes: preferredAxes
        )
        let messages = StoryChoicePlanner.buildPlanningMessages(
            state: state,
            manuscriptTail: tail,
            desiredCount: desiredCount,
            context: planningContext
        )
        let request = LLMRequest(
            model: provider.resolvedModel,
            messages: messages,
            stream: false,
            temperature: StoryChoicePlanner.recommendedTemperature,
            maxTokens: max(provider.maxTokens, 2_048),
            failOnLength: true
        )
        let raw = try await client.complete(request)
        return try StoryChoicePlanner.parseChoices(from: raw, limit: desiredCount)
    }

    // MARK: - 后台冷同步

    private static func scheduleColdDeltaSync(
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
            final class TaskTokenBox: @unchecked Sendable {
                var id: UIBackgroundTaskIdentifier = .invalid
            }
            let box = TaskTokenBox()
            box.id = UIApplication.shared.beginBackgroundTask(
                withName: "NarrativeCommitSync"
            ) {
                MainActor.assumeIsolated {
                    if syncTasks[projectID]?.token == taskToken {
                        cancelPendingSync(projectID: projectID)
                    }
                    let expired = box.id
                    box.id = .invalid
                    if expired != .invalid {
                        UIApplication.shared.endBackgroundTask(expired)
                    }
                }
            }
            defer {
                let remaining = box.id
                box.id = .invalid
                if remaining != .invalid {
                    UIApplication.shared.endBackgroundTask(remaining)
                }
                if syncTasks[projectID]?.token == taskToken {
                    syncTasks[projectID] = nil
                }
            }

            try? await Task.sleep(nanoseconds: NarrativeConfig.Sync.debounceNanoseconds)
            guard !Task.isCancelled else { return }

            guard let provider = store.narrativeSyncProvider,
                  let client = try? store.clientForNarrativeSync()
            else {
                return
            }

            await withProjectSyncLock(projectID: projectID) {
                guard !Task.isCancelled else { return }
                do {
                    // 按入队顺序清空待同步队列，防止连续采纳 A -> B 时取消 A 导致 A 被永久跳过。
                    let queuedIDs = session.narrativeState?.pendingSyncNodeIDs ?? []
                    let targets = queuedIDs.contains(nodeID) ? queuedIDs : (queuedIDs + [nodeID])
                    for targetID in targets {
                        try Task.checkCancellation()
                        guard let currentWorkspace = session.narrativeState,
                              let targetNode = currentWorkspace.storyGraph.nodes[targetID]
                        else {
                            dequeuePendingNode(targetID, in: session)
                            continue
                        }
                        if targetID == nodeID {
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
                        } else if let slice = resolveExcerptSlice(for: targetNode, session: session) {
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
                        } else {
                            dequeuePendingNode(targetID, in: session)
                        }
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
        }
        syncTasks[projectID] = (token: taskToken, task: task)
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
        let currentState = currentWorkspace.currentState()
        let knownEntities = currentState.entityPages.values.sorted { $0.id < $1.id }
        let existingFactsByEntity = Dictionary(
            grouping: currentState.activeFacts.values.filter { !$0.isRetracted },
            by: \.entityID
        )
        let existingBeliefsByCharacter = Dictionary(
            grouping: currentState.epistemicBeliefs.values.filter { !$0.isRetracted },
            by: \.characterID
        )
        let activeThreads = currentState.threads.values
            .filter { !$0.state.isTerminal }
            .sorted { $0.id < $1.id }
        let allSortedEvents = currentState.sortedEpisodicEvents()
        let activeEvents = allSortedEvents.filter { $0.status == .ongoing }
        let recentResolvedEvents = Array(allSortedEvents.filter { $0.status == .resolved }.prefix(4))
        let leadingContext = resolveLeadingContext(
            beforeUTF16: baseUTF16Offset,
            pageIndex: pageIndex,
            session: session,
            maxUTF16: NarrativeConfig.Sync.leadingContextUTF16
        )

        let extractionPayload = DeltaExtractor.buildExtractionPayload(
            excerpt: excerpt,
            leadingContext: leadingContext,
            knownEntities: knownEntities,
            existingFactsByEntity: existingFactsByEntity,
            existingBeliefsByCharacter: existingBeliefsByCharacter,
            activeThreads: activeThreads,
            activeEvents: activeEvents,
            recentResolvedEvents: recentResolvedEvents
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
        let latestState = latestWorkspace.currentState()
        let latestKnownEntities = latestState.entityPages.values.sorted { $0.id < $1.id }
        let latestFactsByEntity = Dictionary(
            grouping: latestState.activeFacts.values.filter { !$0.isRetracted },
            by: \.entityID
        )
        let latestBeliefsByCharacter = Dictionary(
            grouping: latestState.epistemicBeliefs.values.filter { !$0.isRetracted },
            by: \.characterID
        )
        let latestActiveEvents = latestState.sortedEpisodicEvents()
            .filter { $0.status == .ongoing }
        let extraction = try DeltaExtractor.parseDelta(
            from: raw,
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            knownEntities: latestKnownEntities,
            existingFactsByEntity: latestFactsByEntity,
            existingBeliefsByCharacter: latestBeliefsByCharacter,
            activeEvents: latestActiveEvents,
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

        if let store,
           store.settings.autoSceneContextPruning,
           let transition = extraction.sceneTransition,
           transition.shouldAutoPrune {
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

    private static func resolveLeadingContext(
        beforeUTF16: Int,
        pageIndex: Int,
        session: ProjectSession,
        maxUTF16: Int = 200
    ) -> String {
        guard beforeUTF16 > 0, maxUTF16 > 0 else { return "" }
        if session.canReadByPage {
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
                let takeLen = min(nsCurr.length, max(0, localOffset))
                collected += nsCurr.substring(to: takeLen)
            }
            if !collected.isEmpty {
                let tail = PromptComposer.codePointTail(collected, limit: maxUTF16)
                if let nlIdx = tail.firstIndex(of: "\n"),
                   tail.distance(from: tail.startIndex, to: nlIdx) <= 120 {
                    let aligned = String(tail[tail.index(after: nlIdx)...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !aligned.isEmpty { return aligned }
                }
                return tail.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let nsFull = session.manuscript as NSString
        guard nsFull.length > 0 else { return "" }
        let safeEnd = min(beforeUTF16, nsFull.length)
        var start = max(0, safeEnd - maxUTF16)
        if start > 0 && start < nsFull.length {
            let ch = nsFull.character(at: start)
            if ch >= 0xDC00 && ch <= 0xDFFF {
                start -= 1
            }
        }
        return nsFull.substring(with: NSRange(location: start, length: max(0, safeEnd - start)))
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
            let nsPage = pageText as NSString
            let localStart = anchor.utf16Start - pageBase
            if localStart >= 0,
               anchor.utf16Length > 0,
               anchor.utf16Length <= nsPage.length - localStart {
                let span = nsPage.substring(with: NSRange(location: localStart, length: anchor.utf16Length))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if span.count >= 10 {
                    return (String(span.prefix(6_000)), anchor.pageIndex, anchor.utf16Start)
                }
            }
            let cleanPage = pageText.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanPage.count >= 10 {
                return (String(cleanPage.prefix(6_000)), anchor.pageIndex, pageBase)
            }
        }

        let nsFull = session.manuscript as NSString
        if anchor.utf16Start >= 0,
           anchor.utf16Length > 0,
           anchor.utf16Length <= nsFull.length - anchor.utf16Start {
            let span = nsFull.substring(with: NSRange(location: anchor.utf16Start, length: anchor.utf16Length))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if span.count >= 10 {
                return (String(span.prefix(6_000)), anchor.pageIndex, anchor.utf16Start)
            }
        }

        let quote = anchor.quote.trimmingCharacters(in: .whitespacesAndNewlines)
        if quote.count >= 10 {
            return (String(quote.prefix(6_000)), anchor.pageIndex, anchor.utf16Start)
        }
        return nil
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
