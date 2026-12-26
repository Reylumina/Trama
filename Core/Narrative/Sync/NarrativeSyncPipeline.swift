import CoreContextKit
import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation
import os

/// 叙事同步模式：区分采纳后的单节拍增量抽取、全书分段重扫与单类实体刷新。
enum NarrativeSyncMode: String, Sendable {
    case incrementalCommit
    case fullRescan
    case entityRefresh
}

/// 叙事同步统一管线：收敛增量提交、全书重扫与单类实体刷新共用的结构化抽取调用、Delta/实体归约落盘与失败诊断。
@MainActor
enum NarrativeSyncPipeline {

    static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.reylumina.trama",
        category: "NarrativeSync"
    )

    struct IncrementalCommitOutcome {
        let node: PlotNode
        let extraction: DeltaExtractionResult
    }

    struct EntityStageOutput {
        let result: (upserts: [EntityPage], factEvents: [WorldFactEvent])
        let existingEntityIDs: Set<String>
        let entitiesBeforeByID: [String: EntityPage]
        let workingWorkspace: NarrativeState
    }

    struct PlotStageOutput {
        let raw: String
        let mapping: EntityResolver.ExtractionIDMapping
    }

    struct FullRescanChunkCommit {
        let newEntityIDs: [String]
        let eventsUpdated: Int
        let threadsUpdated: Int
    }

    // MARK: - 诊断

    /// 统一记录同步失败；取消类错误属于正常控制流，不写入错误日志。
    static func logFailure(
        _ error: Error,
        mode: NarrativeSyncMode,
        stage: String,
        projectID: String
    ) {
        guard !Task.isCancelled, !error.isLLMCancellation else { return }
        logger.error(
            "\(mode.rawValue, privacy: .public) \(stage, privacy: .public) 失败 project=\(projectID, privacy: .public): \(error.localizedDescription, privacy: .public)"
        )
    }

    // MARK: - 共享抽取调用

    private static func completeStructured(
        _ messages: [LLMMessage],
        temperature: Double,
        context: WorldRequestContext
    ) async throws -> String {
        let raw = try await context.completeStructured(messages, temperature: temperature)
        try Task.checkCancellation()
        return raw
    }

    /// 将单行文本裁剪为带省略号的摘要片段，供剧情节点摘要复用。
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

    // MARK: - 单类实体刷新

    /// 对给定文本执行指定类别（或全部类别）的实体刷新，统一受同步门控串行化并记录失败。
    @discardableResult
    static func refreshEntities(
        from text: String,
        kind: EntityKind? = nil,
        session: ProjectSession,
        store: AppStore
    ) async throws -> (added: Int, updated: Int) {
        let projectID = session.project.id
        do {
            let context = try WorldRequestContext.makeForNarrativeSync(store: store)
            return try await NarrativeSyncGate.shared.withLock(projectID: projectID) {
                let snapshot = session.narrative.ensureState().extractionSnapshot()
                let excerpt = PromptComposer.codePointTail(text, limit: 6_000)
                let extractionPayload = EntityExtractor.buildExtractionPayload(
                    manuscriptTail: excerpt,
                    existingPages: snapshot.knownEntities,
                    existingFactsByEntity: snapshot.factsByEntity,
                    targetKind: kind
                )
                let raw = try await context.completeStructured(extractionPayload.messages)
                try Task.checkCancellation()

                let latestPages = Array(
                    session.narrative.ensureState()
                        .currentState()
                        .entityPages
                        .values
                )
                let parsed = try EntityExtractor.parseEntities(
                    from: raw,
                    existingPages: latestPages,
                    targetKind: kind,
                    idMapping: extractionPayload.mapping,
                    groundingText: excerpt
                )
                if !parsed.upserts.isEmpty {
                    _ = try session.narrative.commitDelta(
                        PlotNodeDelta(entityPageUpserts: parsed.upserts),
                        summary: "更新档案"
                    )
                }
                return (parsed.added, parsed.updated)
            }
        } catch {
            logFailure(error, mode: .entityRefresh, stage: "刷新档案", projectID: projectID)
            throw error
        }
    }

    // MARK: - 增量提交

    /// 对已落盘的采纳节拍执行抽取、Delta 归约与状态落盘；节点已删除或提交代次失效时返回 nil。
    @discardableResult
    static func applyIncrementalCommit(
        nodeID: String,
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        context: WorldRequestContext,
        session: ProjectSession,
        commitGeneration: UInt64? = nil
    ) async throws -> IncrementalCommitOutcome? {
        let projectID = session.project.id
        do {
            if let commitGeneration,
               !NarrativeSyncGate.isCurrentCommitGeneration(commitGeneration, for: projectID) {
                return nil
            }
            guard let currentWorkspace = session.narrative.state,
                  currentWorkspace.storyGraph.nodes[nodeID] != nil
            else {
                return nil
            }
            let beforeSnapshot = currentWorkspace.extractionSnapshot()
            let leadingContext = resolveLeadingContext(
                beforeUTF16: baseUTF16Offset,
                pageIndex: pageIndex,
                session: session,
                maxUTF16: NarrativeConfig.Sync.leadingContextUTF16
            )
            let payload = DeltaExtractor.buildExtractionPayload(
                excerpt: excerpt,
                leadingContext: leadingContext,
                knownEntities: beforeSnapshot.knownEntities,
                existingFactsByEntity: beforeSnapshot.factsByEntity,
                existingBeliefsByCharacter: beforeSnapshot.beliefsByCharacter,
                activeThreads: beforeSnapshot.activeThreads,
                activeEvents: beforeSnapshot.activeEvents,
                recentResolvedEvents: beforeSnapshot.recentResolvedEvents
            )
            let raw = try await completeStructured(
                payload.messages,
                temperature: NarrativeConfig.Sync.deltaTemperature,
                context: context
            )
            if let commitGeneration,
               !NarrativeSyncGate.isCurrentCommitGeneration(commitGeneration, for: projectID) {
                return nil
            }

            guard var latestWorkspace = session.narrative.state,
                  var targetNode = latestWorkspace.storyGraph.nodes[nodeID]
            else {
                return nil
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
                idMapping: payload.mapping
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
            session.narrative.noteUpdated(latestWorkspace)
            return IncrementalCommitOutcome(node: targetNode, extraction: extraction)
        } catch {
            logFailure(error, mode: .incrementalCommit, stage: "增量提交", projectID: projectID)
            throw error
        }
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

    // MARK: - 全书重扫

    /// 阶段 1：抽取并归约实体档案与持久化事实，仅在内存叙事状态演进供阶段 2 读取。
    static func extractEntityStage(
        chunk: ManuscriptSyncChunk,
        nodeID: String,
        pageIndex: Int,
        session: ProjectSession,
        context: WorldRequestContext,
        projectID: String
    ) async throws -> EntityStageOutput {
        do {
            let workspace = session.narrative.ensureState()
            let stateBefore = workspace.currentState()
            let snapshotBefore = stateBefore.extractionSnapshot()
            let existingEntityIDs = Set(snapshotBefore.knownEntities.map(\.id))

            let payload = EntityExtractor.buildExtractionPayload(
                manuscriptTail: chunk.text,
                leadingContext: chunk.leadingContext,
                existingPages: snapshotBefore.knownEntities,
                existingFactsByEntity: snapshotBefore.factsByEntity,
                includeFacts: true
            )
            let raw = try await completeStructured(
                payload.messages,
                temperature: NarrativeConfig.Sync.deltaTemperature,
                context: context
            )

            var workingWorkspace = session.narrative.ensureState()
            let latestSnapshot = workingWorkspace.extractionSnapshot()
            let result = try EntityExtractor.parseEntitiesAndFacts(
                from: raw,
                excerpt: chunk.text,
                nodeID: nodeID,
                pageIndex: pageIndex,
                baseUTF16Offset: chunk.utf16Start,
                existingPages: latestSnapshot.knownEntities,
                existingFactsByEntity: latestSnapshot.factsByEntity,
                idMapping: payload.mapping
            )
            let stage1Delta = PlotNodeDelta(
                entityPageUpserts: result.upserts,
                factEvents: result.factEvents
            )
            if !stage1Delta.isEmpty {
                workingWorkspace.applyLedgerDelta(stage1Delta, sourceNodeID: nodeID)
            }
            return EntityStageOutput(
                result: (upserts: result.upserts, factEvents: result.factEvents),
                existingEntityIDs: existingEntityIDs,
                entitiesBeforeByID: stateBefore.entityPages,
                workingWorkspace: workingWorkspace
            )
        } catch {
            logFailure(error, mode: .fullRescan, stage: "实体抽取", projectID: projectID)
            throw error
        }
    }

    /// 阶段 2：基于阶段 1 归约后的实体视图抽取剧情事件、角色认知、伏笔与层级信号。
    static func extractPlotStage(
        chunk: ManuscriptSyncChunk,
        workingWorkspace: NarrativeState,
        context: WorldRequestContext,
        projectID: String
    ) async throws -> PlotStageOutput {
        do {
            let snapshot = workingWorkspace.extractionSnapshot()
            let payload = DeltaExtractor.buildPlotExtractionPayload(
                excerpt: chunk.text,
                leadingContext: chunk.leadingContext,
                knownEntities: snapshot.knownEntities,
                existingBeliefsByCharacter: snapshot.beliefsByCharacter,
                activeThreads: snapshot.activeThreads,
                activeEvents: snapshot.activeEvents,
                recentResolvedEvents: snapshot.recentResolvedEvents
            )
            let raw = try await completeStructured(
                payload.messages,
                temperature: NarrativeConfig.Sync.deltaTemperature,
                context: context
            )
            return PlotStageOutput(raw: raw, mapping: payload.mapping)
        } catch {
            logFailure(error, mode: .fullRescan, stage: "剧情抽取", projectID: projectID)
            throw error
        }
    }

    /// 归约两阶段结果并追加同步剧情节点，同时更新账本、机械锚点与已同步偏移。
    static func commitFullRescanChunk(
        chunk: ManuscriptSyncChunk,
        nodeID: String,
        pageIndex: Int,
        stage1: EntityStageOutput,
        stage2: PlotStageOutput,
        session: ProjectSession
    ) throws -> FullRescanChunkCommit {
        do {
            // 重载最新叙事状态并按顺序重放两阶段增量，避免阶段 2 等待期间覆盖并发删除或编辑。
            var finalWorkspace = session.narrative.ensureState()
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
                from: stage2.raw,
                excerpt: chunk.text,
                nodeID: nodeID,
                pageIndex: pageIndex,
                baseUTF16Offset: chunk.utf16Start,
                knownEntities: finalSnapshot.knownEntities,
                existingBeliefsByCharacter: finalSnapshot.beliefsByCharacter,
                activeEvents: finalSnapshot.activeEvents,
                idMapping: stage2.mapping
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
            let snippet = compactLineSnippet(chunk.text, limit: 28)
            let summaryText = !sceneSummary.isEmpty ? sceneSummary : (snippet.isEmpty ? "同步正文片段" : snippet)
            let node = PlotNode(
                id: nodeID,
                parentID: finalWorkspace.storyGraph.headNodeID,
                origin: .manuscriptSync,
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
            session.narrative.noteUpdated(finalWorkspace)

            let newIDsThisChunk = stage1.result.upserts
                .filter { !stage1.existingEntityIDs.contains($0.id) }
                .map(\.id)
            return FullRescanChunkCommit(
                newEntityIDs: newIDsThisChunk,
                eventsUpdated: stage2Result.delta.episodicEvents.count,
                threadsUpdated: stage2Result.delta.threadEvents.count
            )
        } catch {
            logFailure(
                error,
                mode: .fullRescan,
                stage: "剧情落盘",
                projectID: session.project.id
            )
            throw error
        }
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
}
