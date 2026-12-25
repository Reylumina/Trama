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
            let end: Int
            if length - cursor <= safeTarget {
                end = length
            } else {
                let rawMaxEnd = min(length, cursor + safeTarget)
                let composed = ns.rangeOfComposedCharacterSequence(at: max(cursor, rawMaxEnd - 1))
                let safeMaxEnd = min(length, max(cursor + 1, composed.location + composed.length))
                let minBoundary = min(safeMaxEnd, cursor + Int(Double(safeTarget) * NarrativeConfig.Sync.chunkMinBoundaryRatio))
                let searchRange = NSRange(location: minBoundary, length: max(0, safeMaxEnd - minBoundary))

                let doubleNewline = ns.range(of: "\n\n", options: .backwards, range: searchRange)
                if doubleNewline.location != NSNotFound {
                    end = doubleNewline.location + doubleNewline.length
                } else {
                    let singleNewline = ns.range(of: "\n", options: .backwards, range: searchRange)
                    if singleNewline.location != NSNotFound {
                        end = singleNewline.location + singleNewline.length
                    } else {
                        end = safeMaxEnd
                    }
                }
            }

            let safeEnd = max(cursor + 1, min(length, end))
            let slice = ns.substring(with: NSRange(location: cursor, length: safeEnd - cursor))
            if !slice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let leadingContext: String
                if cursor > 0 && safeOverlap > 0 {
                    let rawLeadStart = max(0, cursor - safeOverlap)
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
                    leadingContext = ns.substring(
                        with: NSRange(location: safeLeadStart, length: cursor - safeLeadStart)
                    ).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    leadingContext = ""
                }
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
            workspace.syncedManuscriptUTF16Offset = 0
            // 仅清理未挂接非同步子节点的老旧同步节点，防止重扫全书时重复堆叠剧情线。
            let isSyncNode: (PlotNode) -> Bool = { $0.id.hasPrefix("sync_") }
            let prunableSyncIDs = Set(
                workspace.storyGraph.nodes.values
                    .filter { node in
                        isSyncNode(node)
                            && !workspace.storyGraph.descendants(of: node.id).contains {
                                !isSyncNode($0)
                            }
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
            session.noteNarrativeStateUpdated(workspace)
        }

        let startOffset = workspace.syncedManuscriptUTF16Offset
        let fullUTF16Length = session.manuscriptUTF16Length
        let contextLeadUTF16 = NarrativeConfig.Sync.leadingContextUTF16
        let readFromUTF16 = max(0, startOffset - contextLeadUTF16)
        let pageSlices = session.readManuscriptPageSlices(fromUTF16: readFromUTF16)
        let sliceBaseOffset = pageSlices.first?.utf16Start ?? 0
        let windowText = pageSlices.map(\.text).joined()
        let relativeStart = max(0, startOffset - sliceBaseOffset)
        let chunks = splitIntoSyncChunks(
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

        var totalEntitiesAdded = 0
        var totalFactsAdded = 0
        var totalEventsUpdated = 0
        var totalThreadsUpdated = 0
        var newlyCreatedEntityIDs: [String] = []
        var entityTouchCounts: [String: Int] = [:]
        let pageSize = max(1, FileStore.bodyPageSize)

        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()

            workspace = session.ensureNarrativeState()
            let stateBefore = workspace.currentState()
            let knownEntitiesBefore = stateBefore.entityPages.values.sorted { $0.id < $1.id }
            let existingEntityIDs = Set(knownEntitiesBefore.map(\.id))
            let stage1FactsByEntity = Dictionary(
                grouping: stateBefore.activeFacts.values.filter { !$0.isRetracted },
                by: \.entityID
            )

            let nodeID = "sync_\(UUID().uuidString)"
            let pageIndex = max(0, chunk.utf16Start / pageSize)

            // 阶段 1：抽取四类档案与精确动态事实
            onProgress?(
                ManuscriptSyncProgress(
                    completedChunks: index,
                    totalChunks: chunks.count,
                    entitiesAdded: totalEntitiesAdded,
                    eventsUpdated: totalEventsUpdated,
                    threadsUpdated: totalThreadsUpdated,
                    stageLabel: "提取档案"
                )
            )
            let stage1Payload = EntityExtractor.buildExtractionPayload(
                manuscriptTail: chunk.text,
                leadingContext: chunk.leadingContext,
                existingPages: knownEntitiesBefore,
                existingFactsByEntity: stage1FactsByEntity,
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
            let latestStateBeforeStage1 = workingWorkspace.currentState()
            let latestKnownBeforeStage1 = latestStateBeforeStage1.entityPages.values
                .sorted { $0.id < $1.id }
            let latestFactsBeforeStage1 = Dictionary(
                grouping: latestStateBeforeStage1.activeFacts.values.filter { !$0.isRetracted },
                by: \.entityID
            )
            let stage1Result = try EntityExtractor.parseEntitiesAndFacts(
                from: rawStage1,
                excerpt: chunk.text,
                nodeID: nodeID,
                pageIndex: pageIndex,
                baseUTF16Offset: chunk.utf16Start,
                existingPages: latestKnownBeforeStage1,
                existingFactsByEntity: latestFactsBeforeStage1,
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

            // 阶段 2：基于已定型实体抽取剧情事件、伏笔与角色认知盲区
            onProgress?(
                ManuscriptSyncProgress(
                    completedChunks: index,
                    totalChunks: chunks.count,
                    entitiesAdded: totalEntitiesAdded,
                    eventsUpdated: totalEventsUpdated,
                    threadsUpdated: totalThreadsUpdated,
                    stageLabel: "提取剧情"
                )
            )
            let stage2State = workingWorkspace.currentState()
            let stage2Entities = stage2State.entityPages.values.sorted { $0.id < $1.id }
            let stage2BeliefsByCharacter = Dictionary(
                grouping: stage2State.epistemicBeliefs.values.filter { !$0.isRetracted },
                by: \.characterID
            )
            let stage2Threads = stage2State.threads.values
                .filter { !$0.state.isTerminal }
                .sorted { $0.id < $1.id }
            let stage2AllEvents = stage2State.sortedEpisodicEvents()
            let stage2Events = stage2AllEvents.filter { $0.status == .ongoing }
            let stage2RecentResolved = Array(stage2AllEvents.filter { $0.status == .resolved }.prefix(4))
            let stage2Payload = DeltaExtractor.buildPlotExtractionPayload(
                excerpt: chunk.text,
                leadingContext: chunk.leadingContext,
                knownEntities: stage2Entities,
                existingBeliefsByCharacter: stage2BeliefsByCharacter,
                activeThreads: stage2Threads,
                activeEvents: stage2Events,
                recentResolvedEvents: stage2RecentResolved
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

            // 重载最新叙事状态并按顺序重放两阶段增量，避免 stage 2 等待期间覆盖并发删除或编辑。
            var finalWorkspace = session.ensureNarrativeState()
            let safeStage1Upserts = stage1Result.upserts.filter { candidate in
                if existingEntityIDs.contains(candidate.id) {
                    guard let current = finalWorkspace.entityPages[candidate.id] else {
                        return false
                    }
                    if let before = stateBefore.entityPages[candidate.id],
                       current.updatedAt > before.updatedAt {
                        return false
                    }
                }
                return true
            }
            let safeStage1Delta = PlotNodeDelta(
                entityPageUpserts: safeStage1Upserts,
                factEvents: stage1Result.factEvents
            )
            if !safeStage1Delta.isEmpty {
                finalWorkspace.applyLedgerDelta(safeStage1Delta, sourceNodeID: nodeID)
            }
            let finalState = finalWorkspace.currentState()
            let finalEntities = finalState.entityPages.values.sorted { $0.id < $1.id }
            let finalBeliefsByCharacter = Dictionary(
                grouping: finalState.epistemicBeliefs.values.filter { !$0.isRetracted },
                by: \.characterID
            )
            let finalActiveEvents = finalState.sortedEpisodicEvents()
                .filter { $0.status == .ongoing }
            let stage2Result = try DeltaExtractor.parsePlotDelta(
                from: rawStage2,
                excerpt: chunk.text,
                nodeID: nodeID,
                pageIndex: pageIndex,
                baseUTF16Offset: chunk.utf16Start,
                knownEntities: finalEntities,
                existingBeliefsByCharacter: finalBeliefsByCharacter,
                activeEvents: finalActiveEvents,
                idMapping: stage2Payload.mapping
            )

            AnchorExtractor.appendPage(
                chunk.text,
                pageIndex: pageIndex,
                baseUTF16Offset: chunk.utf16Start,
                knownEntities: finalEntities,
                to: &finalWorkspace.anchorIndex
            )

            var combinedDelta = PlotNodeDelta(
                entityPageUpserts: safeStage1Upserts,
                factEvents: stage1Result.factEvents,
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
            let headID = finalWorkspace.storyGraph.headNodeID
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
                parentID: headID,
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

            for upsert in stage1Result.upserts where !upsert.id.isEmpty {
                entityTouchCounts[upsert.id, default: 0] += 1
            }
            for fact in stage1Result.factEvents where !fact.entityID.isEmpty {
                entityTouchCounts[fact.entityID, default: 0] += 1
            }
            let newIDsThisChunk = stage1Result.upserts
                .filter { !existingEntityIDs.contains($0.id) }
                .map(\.id)
            newlyCreatedEntityIDs.append(contentsOf: newIDsThisChunk)
            totalEntitiesAdded += newIDsThisChunk.count
            totalFactsAdded += stage1Result.factEvents.count
            totalEventsUpdated += stage2Result.delta.episodicEvents.count
            totalThreadsUpdated += stage2Result.delta.threadEvents.count

            onProgress?(
                ManuscriptSyncProgress(
                    completedChunks: index + 1,
                    totalChunks: chunks.count,
                    entitiesAdded: totalEntitiesAdded,
                    eventsUpdated: totalEventsUpdated,
                    threadsUpdated: totalThreadsUpdated,
                    stageLabel: ""
                )
            )
        }

        if !newlyCreatedEntityIDs.isEmpty {
            onProgress?(
                ManuscriptSyncProgress(
                    completedChunks: chunks.count,
                    totalChunks: chunks.count,
                    entitiesAdded: totalEntitiesAdded,
                    eventsUpdated: totalEventsUpdated,
                    threadsUpdated: totalThreadsUpdated,
                    stageLabel: "实体去重"
                )
            )
        }
        let removedDuplicates = await deduplicateNewlyCreatedEntities(
            candidateIDs: newlyCreatedEntityIDs,
            client: client,
            provider: provider,
            session: session,
            store: store
        )
        totalEntitiesAdded = max(0, totalEntitiesAdded - removedDuplicates)

        await consolidateTouchedEntitiesIfNeeded(
            touchCounts: entityTouchCounts,
            client: client,
            provider: provider,
            session: session,
            store: store,
            completedChunks: chunks.count,
            totalEntitiesAdded: totalEntitiesAdded,
            totalEventsUpdated: totalEventsUpdated,
            totalThreadsUpdated: totalThreadsUpdated,
            onProgress: onProgress
        )

        var tailWorkspace = session.ensureNarrativeState()
        if tailWorkspace.syncedManuscriptUTF16Offset < fullUTF16Length {
            tailWorkspace.syncedManuscriptUTF16Offset = fullUTF16Length
            session.noteNarrativeStateUpdated(tailWorkspace)
        }

        await CommitCoordinator.consolidatePyramidIfNeeded(
            client: client,
            provider: provider,
            session: session
        )

        return ManuscriptSyncResult(
            processedChunks: chunks.count,
            entitiesAdded: totalEntitiesAdded,
            factsAdded: totalFactsAdded,
            eventsUpdated: totalEventsUpdated,
            threadsUpdated: totalThreadsUpdated
        )
    }

    private static func deduplicateNewlyCreatedEntities(
        candidateIDs: [String],
        client: any LLMClient,
        provider: ProviderSetting,
        session: ProjectSession,
        store: AppStore
    ) async -> Int {
        let uniqueCandidateIDs = EntityResolver.deduplicatedNonEmptyStrings(candidateIDs)
        guard !uniqueCandidateIDs.isEmpty else { return 0 }
        let candidateIDSet = Set(uniqueCandidateIDs)
        var removedCount = 0

        for kind in [EntityKind.character, .location, .artifact, .lore] {
            if Task.isCancelled { break }
            let workspaceSnapshot = session.ensureNarrativeState()
            let allPages = workspaceSnapshot.entityPages
            let candidatesForKind = uniqueCandidateIDs.compactMap { id -> EntityPage? in
                guard let page = allPages[id], page.kind == kind else { return nil }
                return page
            }
            let existingForKind = allPages.values.filter {
                $0.kind == kind && !candidateIDSet.contains($0.id)
            }
            guard let payload = EntityResolver.buildDedupeMessages(
                kind: kind,
                candidates: candidatesForKind,
                existing: existingForKind
            ) else {
                continue
            }

            let request = LLMRequest(
                model: provider.resolvedModel,
                messages: payload.messages,
                stream: false,
                temperature: NarrativeConfig.Sync.dedupeTemperature,
                maxTokens: max(provider.maxTokens, NarrativeConfig.Sync.dedupeMaxTokens),
                thinkingIntent: .disabled,
                failOnLength: true
            )
            let raw: String
            do {
                raw = try await completeWithBackoff(client: client, request: request)
            } catch {
                if error.isLLMCancellation { break }
                continue
            }
            guard let suggestions = EntityResolver.parseDedupeResponse(
                from: raw,
                candidateIDs: payload.candidateIDs,
                existingIDs: payload.existingIDs
            ),
                  !suggestions.isEmpty else {
                continue
            }

            var latestWorkspace = session.ensureNarrativeState()
            let validDirectives = suggestions.compactMap { suggestion -> EntityMergeDirective? in
                guard suggestion.sourceID != suggestion.targetID,
                      let sourcePage = latestWorkspace.entityPages[suggestion.sourceID],
                      let targetPage = latestWorkspace.entityPages[suggestion.targetID],
                      sourcePage.kind == targetPage.kind,
                      !sourcePage.isLocked,
                      !targetPage.isLocked else {
                    return nil
                }
                return EntityMergeDirective(
                    sourceID: suggestion.sourceID,
                    targetID: suggestion.targetID,
                    canonicalName: suggestion.canonicalName,
                    extraAliases: suggestion.extraAliases
                )
            }
            guard !validDirectives.isEmpty else { continue }

            let mergeDelta = PlotNodeDelta(entityMerges: validDirectives)
            let beforeCount = latestWorkspace.entityPages.count
            if (try? latestWorkspace.amendHeadLedger(mergeDelta)) != nil {
                removedCount += max(0, beforeCount - latestWorkspace.entityPages.count)
                session.noteNarrativeStateUpdated(latestWorkspace)
            }
        }
        return removedCount
    }

    /// 条件触发终态实体整理 Pass：清理被反复改写或近况膨胀实体的跨字段重复与过时近况，
    /// 以头节点账本修订补丁落盘，不新增剧情节点，仅更新档案与近况（`episodicEvents` 为空）。
    private static func consolidateTouchedEntitiesIfNeeded(
        touchCounts: [String: Int],
        client: any LLMClient,
        provider: ProviderSetting,
        session: ProjectSession,
        store: AppStore,
        completedChunks: Int,
        totalEntitiesAdded: Int,
        totalEventsUpdated: Int,
        totalThreadsUpdated: Int,
        onProgress: (@MainActor @Sendable (ManuscriptSyncProgress) -> Void)?
    ) async {
        guard !Task.isCancelled else { return }
        let workspaceSnapshot = session.ensureNarrativeState()
        let stateSnapshot = workspaceSnapshot.currentState()
        let factsByEntity = Dictionary(
            grouping: stateSnapshot.activeFacts.values.filter { !$0.isRetracted },
            by: \.entityID
        )
        let targets = EntityExtractor.entitiesNeedingConsolidation(
            pages: Array(stateSnapshot.entityPages.values.filter { !$0.isLocked }),
            factsByEntity: factsByEntity,
            touchCounts: touchCounts,
            limit: 12
        )
        guard !targets.isEmpty else { return }

        onProgress?(
            ManuscriptSyncProgress(
                completedChunks: completedChunks,
                totalChunks: max(completedChunks, 1),
                entitiesAdded: totalEntitiesAdded,
                eventsUpdated: totalEventsUpdated,
                threadsUpdated: totalThreadsUpdated,
                stageLabel: "整理档案"
            )
        )

        let payload = EntityExtractor.buildConsolidationPayload(
            pages: targets,
            factsByEntity: factsByEntity
        )
        let request = LLMRequest(
            model: provider.resolvedModel,
            messages: payload.messages,
            stream: false,
            temperature: NarrativeConfig.Sync.dedupeTemperature,
            maxTokens: max(provider.maxTokens, NarrativeConfig.Sync.stageMaxTokens),
            thinkingIntent: .disabled,
            failOnLength: true
        )
        let raw: String
        do {
            raw = try await completeWithBackoff(client: client, request: request)
        } catch {
            return
        }
        var latestWorkspace = session.ensureNarrativeState()
        let headID = latestWorkspace.storyGraph.headNodeID
        guard !Task.isCancelled,
              let consolidationDelta = try? EntityExtractor.parseConsolidationResult(
                  from: raw,
                  targetPages: targets,
                  factsByEntity: factsByEntity,
                  idMapping: payload.mapping,
                  nodeID: headID
              ),
              !consolidationDelta.isEmpty else {
            return
        }

        if (try? latestWorkspace.amendHeadLedger(consolidationDelta)) != nil {
            session.noteNarrativeStateUpdated(latestWorkspace)
        }
    }

    /// 对 HTTP 429 / 5xx 及瞬态网络错误执行有界指数退避重试，避免长篇同步因单次限流中断。
    private static func completeWithBackoff(
        client: any LLMClient,
        request: LLMRequest,
        maxAttempts: Int = 3
    ) async throws -> String {
        var attempt = 0
        var delayNs: UInt64 = 1_500_000_000
        while true {
            attempt += 1
            do {
                return try await client.complete(request)
            } catch {
                if error.isLLMCancellation || attempt >= maxAttempts || !isTransientRetryable(error) {
                    throw error
                }
                try await Task.sleep(nanoseconds: delayNs)
                delayNs = min(delayNs * 2, 12_000_000_000)
            }
        }
    }

    private static func isTransientRetryable(_ error: Error) -> Bool {
        if let llm = error as? LLMError {
            if case .http(let status, _) = llm {
                return status == 429 || (500...599).contains(status)
            }
            return false
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed:
                return true
            default:
                return false
            }
        }
        return false
    }
}
