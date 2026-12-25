import Foundation

struct ManuscriptSyncChunk: Equatable {
    let text: String
    let utf16Start: Int
    let utf16End: Int
    let leadingContext: String

    init(text: String, utf16Start: Int, utf16End: Int, leadingContext: String = "") {
        self.text = text
        self.utf16Start = utf16Start
        self.utf16End = utf16End
        self.leadingContext = leadingContext
    }
}

struct ManuscriptSyncProgress: Equatable {
    let completedChunks: Int
    let totalChunks: Int
    let entitiesAdded: Int
    let eventsUpdated: Int
    let threadsUpdated: Int
    let stageLabel: String

    init(
        completedChunks: Int,
        totalChunks: Int,
        entitiesAdded: Int,
        eventsUpdated: Int,
        threadsUpdated: Int,
        stageLabel: String = ""
    ) {
        self.completedChunks = completedChunks
        self.totalChunks = totalChunks
        self.entitiesAdded = entitiesAdded
        self.eventsUpdated = eventsUpdated
        self.threadsUpdated = threadsUpdated
        self.stageLabel = stageLabel
    }
}

struct ManuscriptSyncResult: Equatable {
    let processedChunks: Int
    let entitiesAdded: Int
    let factsAdded: Int
    let eventsUpdated: Int
    let threadsUpdated: Int
}

/// 分段全书同步器：按记录的同步位置顺序扫描正文，分阶段更新档案、事实、关键事件、伏笔与剧情节点。
@MainActor
enum ManuscriptSyncEngine {

    /// 按自然段或换行边界切分未同步的正文区间（UTF-16 安全，不截断代理对），并为续段附带按段落对齐的只读前情参考。
    static func splitIntoSyncChunks(
        fullText: String,
        startUTF16: Int,
        targetChunkUTF16: Int = NarrativeConfig.Sync.chunkTargetUTF16,
        contextOverlapUTF16: Int = NarrativeConfig.Sync.leadingContextUTF16
    ) -> [ManuscriptSyncChunk] {
        let ns = fullText as NSString
        let length = ns.length
        guard length > 0 else { return [] }

        var cursor = max(0, startUTF16)
        guard cursor < length else { return [] }
        cursor = ns.rangeOfComposedCharacterSequence(at: cursor).location

        let safeTarget = max(1, targetChunkUTF16)
        let safeOverlap = max(0, contextOverlapUTF16)
        var chunks: [ManuscriptSyncChunk] = []

        while cursor < length {
            let safeEnd = findChunkEnd(in: ns, from: cursor, length: length, targetChunkUTF16: safeTarget)
            let slice = ns.substring(with: NSRange(location: cursor, length: safeEnd - cursor))
            if !slice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let leadingContext = extractLeadingContext(in: ns, before: cursor, overlapUTF16: safeOverlap)
                chunks.append(
                    ManuscriptSyncChunk(
                        text: slice,
                        utf16Start: cursor,
                        utf16End: safeEnd,
                        leadingContext: leadingContext
                    )
                )
            }
            cursor = safeEnd
        }

        return chunks
    }

    private static func findChunkEnd(
        in ns: NSString,
        from cursor: Int,
        length: Int,
        targetChunkUTF16: Int
    ) -> Int {
        guard length - cursor > targetChunkUTF16 else { return length }
        let rawMaxEnd = min(length, cursor + targetChunkUTF16)
        let composed = ns.rangeOfComposedCharacterSequence(at: max(cursor, rawMaxEnd - 1))
        let safeMaxEnd = min(length, max(cursor + 1, composed.location + composed.length))
        let minBoundary = min(
            safeMaxEnd,
            cursor + Int(Double(targetChunkUTF16) * NarrativeConfig.Sync.chunkMinBoundaryRatio)
        )
        let searchRange = NSRange(location: minBoundary, length: max(0, safeMaxEnd - minBoundary))
        let doubleNewline = ns.range(of: "\n\n", options: .backwards, range: searchRange)
        if doubleNewline.location != NSNotFound {
            return max(cursor + 1, min(length, doubleNewline.location + doubleNewline.length))
        }
        let singleNewline = ns.range(of: "\n", options: .backwards, range: searchRange)
        if singleNewline.location != NSNotFound {
            return max(cursor + 1, min(length, singleNewline.location + singleNewline.length))
        }
        return max(cursor + 1, min(length, safeMaxEnd))
    }

    private static func extractLeadingContext(
        in ns: NSString,
        before cursor: Int,
        overlapUTF16: Int
    ) -> String {
        guard cursor > 0, overlapUTF16 > 0 else { return "" }
        let rawLeadStart = max(0, cursor - overlapUTF16)
        var safeLeadStart = ns.rangeOfComposedCharacterSequence(at: rawLeadStart).location
        // 若回溯起点不在文首，尽量对齐到其后首个换行符，避免从句中截断前情。
        if safeLeadStart > 0 {
            let alignRange = NSRange(
                location: safeLeadStart,
                length: min(NarrativeConfig.Sync.paragraphAlignWindowUTF16, cursor - safeLeadStart)
            )
            let nl = ns.range(of: "\n", options: [], range: alignRange)
            if nl.location != NSNotFound, nl.location + nl.length < cursor {
                safeLeadStart = nl.location + nl.length
            }
        }
        return ns.substring(with: NSRange(location: safeLeadStart, length: cursor - safeLeadStart))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 沿上次同步位置分段抽取出档案、事实、关键事件、伏笔与剧情节点，每段即时落盘以支持断点续跑。
    @discardableResult
    static func syncManuscript(
        session: ProjectSession,
        store: AppStore,
        rescanFromStart: Bool = false,
        targetChunkUTF16: Int = 3_500,
        onProgress: (@MainActor (ManuscriptSyncProgress) -> Void)? = nil
    ) async throws -> ManuscriptSyncResult {
        guard let provider = store.narrativeSyncProvider else {
            throw LLMError.notConfigured
        }
        let client = try store.clientForNarrativeSync()

        let projectID = session.project.id
        return try await CommitCoordinator.withProjectSyncLock(projectID: projectID) {
            try await syncManuscriptLocked(
                session: session,
                store: store,
                provider: provider,
                client: client,
                rescanFromStart: rescanFromStart,
                targetChunkUTF16: targetChunkUTF16,
                onProgress: onProgress
            )
        }
    }

    struct ChunkSyncMetrics {
        var entitiesAdded = 0
        var factsAdded = 0
        var eventsUpdated = 0
        var threadsUpdated = 0
        var newlyCreatedEntityIDs: [String] = []
        var entityTouchCounts: [String: Int] = [:]
    }

    private struct Stage1Output {
        let result: (upserts: [EntityPage], factEvents: [WorldFactEvent])
        let existingEntityIDs: Set<String>
        let entitiesBeforeByID: [String: EntityPage]
        let workingWorkspace: NarrativeState
    }

    private static func resetWorkspaceForFullRescan(_ workspace: inout NarrativeState) {
        workspace.syncedManuscriptUTF16Offset = 0
        // 仅清理未挂接非同步子节点的老旧同步节点，防止重扫全书时重复堆叠剧情线。
        let isSyncNode: (PlotNode) -> Bool = { $0.id.hasPrefix("sync_") }
        let prunableSyncIDs = Set(
            workspace.storyGraph.nodes.values
                .filter { node in
                    isSyncNode(node)
                        && !workspace.storyGraph.descendants(of: node.id).contains { !isSyncNode($0) }
                }
                .map(\.id)
        )
        if !prunableSyncIDs.isEmpty {
            _ = workspace.storyGraph.pruneSubtree { prunableSyncIDs.contains($0.id) }
        }
        // 重扫必须同步重置活账本、机械锚点与金字塔，消除旧同步节点的残留状态。
        workspace.realignLedgersToHead()
        workspace.anchorIndex = AnchorIndex()
        workspace.pyramid = NarrativePyramid()
    }

    private static func prepareSyncChunks(
        session: ProjectSession,
        startOffset: Int,
        targetChunkUTF16: Int
    ) -> [ManuscriptSyncChunk] {
        let readFromUTF16 = max(0, startOffset - NarrativeConfig.Sync.leadingContextUTF16)
        let pageSlices = session.readManuscriptPageSlices(fromUTF16: readFromUTF16)
        let sliceBaseOffset = pageSlices.first?.utf16Start ?? 0
        let windowText = pageSlices.map(\.text).joined()
        let relativeStart = max(0, startOffset - sliceBaseOffset)
        return splitIntoSyncChunks(
            fullText: windowText,
            startUTF16: relativeStart,
            targetChunkUTF16: targetChunkUTF16
        ).map { chunk in
            ManuscriptSyncChunk(
                text: chunk.text,
                utf16Start: chunk.utf16Start + sliceBaseOffset,
                utf16End: chunk.utf16End + sliceBaseOffset,
                leadingContext: chunk.leadingContext
            )
        }
    }

    private static func syncManuscriptLocked(
        session: ProjectSession,
        store: AppStore,
        provider: ProviderSetting,
        client: any LLMClient,
        rescanFromStart: Bool,
        targetChunkUTF16: Int,
        onProgress: (@MainActor (ManuscriptSyncProgress) -> Void)?
    ) async throws -> ManuscriptSyncResult {
        var workspace = session.ensureNarrativeState()
        if rescanFromStart {
            resetWorkspaceForFullRescan(&workspace)
            session.noteNarrativeStateUpdated(workspace)
        }

        let fullUTF16Length = session.manuscriptUTF16Length
        let chunks = prepareSyncChunks(
            session: session,
            startOffset: workspace.syncedManuscriptUTF16Offset,
            targetChunkUTF16: targetChunkUTF16
        )
        guard !chunks.isEmpty else {
            if workspace.syncedManuscriptUTF16Offset < fullUTF16Length {
                workspace.syncedManuscriptUTF16Offset = fullUTF16Length
                session.noteNarrativeStateUpdated(workspace)
            }
            return ManuscriptSyncResult(
                processedChunks: 0,
                entitiesAdded: 0,
                factsAdded: 0,
                eventsUpdated: 0,
                threadsUpdated: 0
            )
        }

        var metrics = ChunkSyncMetrics()
        let pageSize = max(1, FileStore.bodyPageSize)
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            try await syncSingleChunk(
                chunk,
                index: index,
                totalCount: chunks.count,
                session: session,
                provider: provider,
                client: client,
                pageSize: pageSize,
                metrics: &metrics,
                onProgress: onProgress
            )
        }

        return await finalizeSyncBatch(
            chunksCount: chunks.count,
            fullUTF16Length: fullUTF16Length,
            metrics: &metrics,
            session: session,
            store: store,
            provider: provider,
            client: client,
            onProgress: onProgress
        )
    }

    private static func syncSingleChunk(
        _ chunk: ManuscriptSyncChunk,
        index: Int,
        totalCount: Int,
        session: ProjectSession,
        provider: ProviderSetting,
        client: any LLMClient,
        pageSize: Int,
        metrics: inout ChunkSyncMetrics,
        onProgress: (@MainActor (ManuscriptSyncProgress) -> Void)?
    ) async throws {
        let nodeID = "sync_\(UUID().uuidString)"
        let pageIndex = max(0, chunk.utf16Start / pageSize)

        onProgress?(
            ManuscriptSyncProgress(
                completedChunks: index,
                totalChunks: totalCount,
                entitiesAdded: metrics.entitiesAdded,
                eventsUpdated: metrics.eventsUpdated,
                threadsUpdated: metrics.threadsUpdated,
                stageLabel: "提取档案"
            )
        )
        let stage1 = try await runStage1EntityExtraction(
            chunk: chunk,
            nodeID: nodeID,
            pageIndex: pageIndex,
            session: session,
            provider: provider,
            client: client
        )

        onProgress?(
            ManuscriptSyncProgress(
                completedChunks: index,
                totalChunks: totalCount,
                entitiesAdded: metrics.entitiesAdded,
                eventsUpdated: metrics.eventsUpdated,
                threadsUpdated: metrics.threadsUpdated,
                stageLabel: "提取剧情"
            )
        )
        let stage2PayloadAndRaw = try await runStage2PlotExtraction(
            chunk: chunk,
            workingWorkspace: stage1.workingWorkspace,
            provider: provider,
            client: client
        )

        let chunkCounts = try commitSyncedChunkNode(
            chunk: chunk,
            nodeID: nodeID,
            pageIndex: pageIndex,
            stage1: stage1,
            rawStage2: stage2PayloadAndRaw.raw,
            stage2Mapping: stage2PayloadAndRaw.mapping,
            session: session
        )
        metrics.newlyCreatedEntityIDs.append(contentsOf: chunkCounts.newEntityIDs)
        metrics.entitiesAdded += chunkCounts.newEntityIDs.count
        metrics.factsAdded += stage1.result.factEvents.count
        metrics.eventsUpdated += chunkCounts.eventsUpdated
        metrics.threadsUpdated += chunkCounts.threadsUpdated
        for upsert in stage1.result.upserts where !upsert.id.isEmpty {
            metrics.entityTouchCounts[upsert.id, default: 0] += 1
        }
        for fact in stage1.result.factEvents where !fact.entityID.isEmpty {
            metrics.entityTouchCounts[fact.entityID, default: 0] += 1
        }

        onProgress?(
            ManuscriptSyncProgress(
                completedChunks: index + 1,
                totalChunks: totalCount,
                entitiesAdded: metrics.entitiesAdded,
                eventsUpdated: metrics.eventsUpdated,
                threadsUpdated: metrics.threadsUpdated,
                stageLabel: ""
            )
        )
    }

    private static func runStage1EntityExtraction(
        chunk: ManuscriptSyncChunk,
        nodeID: String,
        pageIndex: Int,
        session: ProjectSession,
        provider: ProviderSetting,
        client: any LLMClient
    ) async throws -> Stage1Output {
        let workspace = session.ensureNarrativeState()
        let stateBefore = workspace.currentState()
        let snapshotBefore = stateBefore.extractionSnapshot()
        let existingEntityIDs = Set(snapshotBefore.knownEntities.map(\.id))

        let stage1Payload = EntityExtractor.buildExtractionPayload(
            manuscriptTail: chunk.text,
            leadingContext: chunk.leadingContext,
            existingPages: snapshotBefore.knownEntities,
            existingFactsByEntity: snapshotBefore.factsByEntity,
            includeFacts: true
        )
        let stage1Request = LLMRequest(
            model: provider.resolvedModel,
            messages: stage1Payload.messages,
            stream: false,
            temperature: CommitCoordinator.deltaExtractionTemperature,
            maxTokens: max(provider.maxTokens, NarrativeConfig.Sync.stageMaxTokens),
            thinkingIntent: .disabled,
            failOnLength: true
        )
        let rawStage1 = try await completeWithBackoff(client: client, request: stage1Request)
        try Task.checkCancellation()

        var workingWorkspace = session.ensureNarrativeState()
        let latestSnapshot = workingWorkspace.extractionSnapshot()
        let stage1Result = try EntityExtractor.parseEntitiesAndFacts(
            from: rawStage1,
            excerpt: chunk.text,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: chunk.utf16Start,
            existingPages: latestSnapshot.knownEntities,
            existingFactsByEntity: latestSnapshot.factsByEntity,
            idMapping: stage1Payload.mapping
        )
        let stage1Delta = PlotNodeDelta(
            entityPageUpserts: stage1Result.upserts,
            factEvents: stage1Result.factEvents
        )
        if !stage1Delta.isEmpty {
            // 仅在内存叙事状态演进供阶段 2 读取，待两阶段均成功后随 PlotNode 原子落盘。
            workingWorkspace.applyLedgerDelta(stage1Delta, sourceNodeID: nodeID)
        }
        return Stage1Output(
            result: stage1Result,
            existingEntityIDs: existingEntityIDs,
            entitiesBeforeByID: stateBefore.entityPages,
            workingWorkspace: workingWorkspace
        )
    }

    private static func runStage2PlotExtraction(
        chunk: ManuscriptSyncChunk,
        workingWorkspace: NarrativeState,
        provider: ProviderSetting,
        client: any LLMClient
    ) async throws -> (raw: String, mapping: EntityResolver.ExtractionIDMapping) {
        let stage2Snapshot = workingWorkspace.extractionSnapshot()
        let stage2Payload = DeltaExtractor.buildPlotExtractionPayload(
            excerpt: chunk.text,
            leadingContext: chunk.leadingContext,
            knownEntities: stage2Snapshot.knownEntities,
            existingBeliefsByCharacter: stage2Snapshot.beliefsByCharacter,
            activeThreads: stage2Snapshot.activeThreads,
            activeEvents: stage2Snapshot.activeEvents,
            recentResolvedEvents: stage2Snapshot.recentResolvedEvents
        )
        let stage2Request = LLMRequest(
            model: provider.resolvedModel,
            messages: stage2Payload.messages,
            stream: false,
            temperature: CommitCoordinator.deltaExtractionTemperature,
            maxTokens: max(provider.maxTokens, NarrativeConfig.Sync.stageMaxTokens),
            thinkingIntent: .disabled,
            failOnLength: true
        )
        let rawStage2 = try await completeWithBackoff(client: client, request: stage2Request)
        try Task.checkCancellation()
        return (raw: rawStage2, mapping: stage2Payload.mapping)
    }

    private static func filterConcurrentSafeUpserts(
        _ upserts: [EntityPage],
        existingEntityIDs: Set<String>,
        entitiesBeforeByID: [String: EntityPage],
        in latestWorkspace: NarrativeState
    ) -> [EntityPage] {
        upserts.filter { candidate in
            guard existingEntityIDs.contains(candidate.id) else { return true }
            guard let current = latestWorkspace.entityPages[candidate.id] else { return false }
            if let before = entitiesBeforeByID[candidate.id], current.updatedAt > before.updatedAt {
                return false
            }
            return true
        }
    }

    private static func commitSyncedChunkNode(
        chunk: ManuscriptSyncChunk,
        nodeID: String,
        pageIndex: Int,
        stage1: Stage1Output,
        rawStage2: String,
        stage2Mapping: EntityResolver.ExtractionIDMapping,
        session: ProjectSession
    ) throws -> (newEntityIDs: [String], eventsUpdated: Int, threadsUpdated: Int) {
        // 重载最新叙事状态并按顺序重放两阶段增量，避免 stage 2 等待期间覆盖并发删除或编辑。
        var finalWorkspace = session.ensureNarrativeState()
        let safeStage1Upserts = filterConcurrentSafeUpserts(
            stage1.result.upserts,
            existingEntityIDs: stage1.existingEntityIDs,
            entitiesBeforeByID: stage1.entitiesBeforeByID,
            in: finalWorkspace
        )
        let safeStage1Delta = PlotNodeDelta(
            entityPageUpserts: safeStage1Upserts,
            factEvents: stage1.result.factEvents
        )
        if !safeStage1Delta.isEmpty {
            finalWorkspace.applyLedgerDelta(safeStage1Delta, sourceNodeID: nodeID)
        }
        let finalSnapshot = finalWorkspace.extractionSnapshot()
        let stage2Result = try DeltaExtractor.parsePlotDelta(
            from: rawStage2,
            excerpt: chunk.text,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: chunk.utf16Start,
            knownEntities: finalSnapshot.knownEntities,
            existingBeliefsByCharacter: finalSnapshot.beliefsByCharacter,
            activeEvents: finalSnapshot.activeEvents,
            idMapping: stage2Mapping
        )

        AnchorExtractor.appendPage(
            chunk.text,
            pageIndex: pageIndex,
            baseUTF16Offset: chunk.utf16Start,
            knownEntities: finalSnapshot.knownEntities,
            to: &finalWorkspace.anchorIndex
        )

        var combinedDelta = PlotNodeDelta(
            entityPageUpserts: safeStage1Upserts,
            factEvents: stage1.result.factEvents,
            epistemicBeliefs: stage2Result.delta.epistemicBeliefs,
            threadEvents: stage2Result.delta.threadEvents,
            episodicEvents: stage2Result.delta.episodicEvents,
            pyramidPatch: stage2Result.delta.pyramidPatch
        )
        if combinedDelta.pyramidPatch == nil {
            combinedDelta.pyramidPatch = NarrativePyramidPatch(
                anchorIndexVersion: finalWorkspace.anchorIndex.version
            )
        } else if combinedDelta.pyramidPatch?.anchorIndexVersion == nil {
            combinedDelta.pyramidPatch?.anchorIndexVersion = finalWorkspace.anchorIndex.version
        }

        let trimmedChunk = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let anchor = TextSpanAnchor.make(
            pageIndex: pageIndex,
            utf16Start: chunk.utf16Start,
            utf16Length: max(0, chunk.utf16End - chunk.utf16Start),
            quote: String(trimmedChunk.prefix(80)),
            paragraphText: trimmedChunk
        )
        let sceneSummary = combinedDelta.pyramidPatch?.addedRecentSceneCards.first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let snippet = CommitCoordinator.compactLineSnippet(chunk.text, limit: 28)
        let summaryText = !sceneSummary.isEmpty ? sceneSummary : (snippet.isEmpty ? "同步正文片段" : snippet)
        let node = PlotNode(
            id: nodeID,
            parentID: finalWorkspace.storyGraph.headNodeID,
            summary: summaryText,
            manuscriptAnchor: anchor,
            sourceMessageID: nil,
            delta: combinedDelta
        )

        try finalWorkspace.storyGraph.appendNode(node)
        var stage2ApplyDelta = stage2Result.delta
        stage2ApplyDelta.pyramidPatch = combinedDelta.pyramidPatch
        finalWorkspace.applyLedgerDelta(stage2ApplyDelta, sourceNodeID: nodeID)
        finalWorkspace.syncedManuscriptUTF16Offset = max(
            finalWorkspace.syncedManuscriptUTF16Offset,
            chunk.utf16End
        )
        session.noteNarrativeStateUpdated(finalWorkspace)

        let newIDsThisChunk = stage1.result.upserts
            .filter { !stage1.existingEntityIDs.contains($0.id) }
            .map(\.id)
        return (
            newEntityIDs: newIDsThisChunk,
            eventsUpdated: stage2Result.delta.episodicEvents.count,
            threadsUpdated: stage2Result.delta.threadEvents.count
        )
    }
}
