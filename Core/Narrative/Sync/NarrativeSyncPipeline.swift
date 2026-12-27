import CoreContextKit
import CoreLLMKit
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

/// 叙事同步统一管线：以实例上下文持有 `(session, context, projectID, commitGeneration)`，
/// 消除跨 4 个文件多层静态方法重复透传参数。
@MainActor
final class NarrativeSyncPipeline {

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
        let factsAdded: Int
        let eventsUpdated: Int
        let threadsUpdated: Int
    }

    let session: ProjectSession
    let context: WorldRequestContext
    let projectID: String
    let commitGeneration: UInt64?

    init(
        session: ProjectSession,
        context: WorldRequestContext,
        commitGeneration: UInt64? = nil
    ) {
        self.session = session
        self.context = context
        self.projectID = session.project.id
        self.commitGeneration = commitGeneration
    }

    // MARK: - 诊断与纯工具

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

    func completeStructured(
        _ messages: [LLMMessage],
        temperature: Double
    ) async throws -> String {
        let raw = try await context.completeStructured(messages, temperature: temperature)
        try Task.checkCancellation()
        return raw
    }

    func isCommitGenerationValid() -> Bool {
        guard let commitGeneration else { return true }
        return ProjectPersistenceRuntime.isCurrentCommitGeneration(commitGeneration, for: projectID)
    }

    // MARK: - 单类实体刷新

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
            let pipeline = NarrativeSyncPipeline(session: session, context: context)
            return try await ProjectPersistenceRuntime.withLock(projectID: projectID) {
                try await pipeline.performRefreshEntities(from: text, kind: kind)
            }
        } catch {
            logFailure(error, mode: .entityRefresh, stage: "刷新档案", projectID: projectID)
            throw error
        }
    }

    private func performRefreshEntities(
        from text: String,
        kind: EntityKind?
    ) async throws -> (added: Int, updated: Int) {
        let snapshot = session.narrative.ensureState().extractionSnapshot()
        let excerpt = UTF16Boundary.codePointTail(text, limit: 6_000)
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

    // MARK: - 增量提交

    @discardableResult
    func applyIncrementalCommit(
        nodeID: String,
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int
    ) async throws -> IncrementalCommitOutcome? {
        do {
            guard isCommitGenerationValid() else { return nil }
            guard let currentWorkspace = session.narrative.state,
                  currentWorkspace.storyGraph.nodes[nodeID] != nil
            else {
                return nil
            }
            let beforeSnapshot = currentWorkspace.extractionSnapshot()
            let leadingContext = resolveLeadingContext(
                beforeUTF16: baseUTF16Offset,
                pageIndex: pageIndex,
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
                temperature: NarrativeConfig.Sync.deltaTemperature
            )
            guard isCommitGenerationValid() else { return nil }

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
            if nodeID == latestWorkspace.storyGraph.headNodeID && targetNode.amendments.isEmpty {
                latestWorkspace.applyLedgerDelta(updatedDelta, sourceNodeID: nodeID)
            } else {
                latestWorkspace.realignLedgersToHead()
            }
            latestWorkspace.pendingSyncNodeIDs.removeAll { $0 == nodeID }
            latestWorkspace.syncedManuscriptUTF16Offset = max(
                latestWorkspace.syncedManuscriptUTF16Offset,
                baseUTF16Offset + (excerpt as NSString).length
            )
            session.narrative.noteUpdated(latestWorkspace)
            return IncrementalCommitOutcome(node: targetNode, extraction: extraction)
        } catch {
            Self.logFailure(error, mode: .incrementalCommit, stage: "增量提交", projectID: projectID)
            throw error
        }
    }

    private func resolveLeadingContext(
        beforeUTF16: Int,
        pageIndex: Int,
        maxUTF16: Int = 200
    ) -> String {
        guard beforeUTF16 > 0, maxUTF16 > 0 else { return "" }
        if session.canReadByPage,
           let paged = resolvePagedLeadingContext(
               beforeUTF16: beforeUTF16,
               pageIndex: pageIndex,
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

    private func resolvePagedLeadingContext(
        beforeUTF16: Int,
        pageIndex: Int,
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
        let tail = UTF16Boundary.codePointTail(collected, limit: maxUTF16)
        if let nlIdx = tail.firstIndex(of: "\n"),
           tail.distance(from: tail.startIndex, to: nlIdx) <= 120 {
            let aligned = String(tail[tail.index(after: nlIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !aligned.isEmpty { return aligned }
        }
        return tail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 全书重扫

    func extractEntityStage(
        chunk: ManuscriptSyncChunk,
        nodeID: String,
        pageIndex: Int,
        stagedWorkspace: NarrativeState? = nil
    ) async throws -> EntityStageOutput {
        do {
            let workspace = stagedWorkspace ?? session.narrative.ensureState()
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
                temperature: NarrativeConfig.Sync.deltaTemperature
            )

            var workingWorkspace = stagedWorkspace ?? session.narrative.ensureState()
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
            Self.logFailure(error, mode: .fullRescan, stage: "实体抽取", projectID: projectID)
            throw error
        }
    }

    func extractPlotStage(
        chunk: ManuscriptSyncChunk,
        workingWorkspace: NarrativeState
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
                temperature: NarrativeConfig.Sync.deltaTemperature
            )
            return PlotStageOutput(raw: raw, mapping: payload.mapping)
        } catch {
            Self.logFailure(error, mode: .fullRescan, stage: "剧情抽取", projectID: projectID)
            throw error
        }
    }

    func commitFullRescanChunk(
        chunk: ManuscriptSyncChunk,
        nodeID: String,
        pageIndex: Int,
        stage1: EntityStageOutput,
        stage2: PlotStageOutput,
        stagedWorkspace: NarrativeState? = nil
    ) throws -> FullRescanChunkCommit {
        do {
            var finalWorkspace = stagedWorkspace ?? session.narrative.ensureState()
            let safeStage1Upserts = Self.filterConcurrentSafeUpserts(
                stage1.result.upserts,
                existingEntityIDs: stage1.existingEntityIDs,
                entitiesBeforeByID: stage1.entitiesBeforeByID,
                in: finalWorkspace
            )
            if !safeStage1Upserts.isEmpty {
                finalWorkspace.applyLedgerDelta(
                    PlotNodeDelta(entityPageUpserts: safeStage1Upserts),
                    sourceNodeID: nodeID
                )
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

            let suppressFactEvents = stage2Result.sceneTransition?.previousLayer == .subjectiveInsert
            let effectiveFactEvents = suppressFactEvents ? [] : stage1.result.factEvents
            if !effectiveFactEvents.isEmpty {
                finalWorkspace.applyLedgerDelta(
                    PlotNodeDelta(factEvents: effectiveFactEvents),
                    sourceNodeID: nodeID
                )
            }

            AnchorExtractor.appendPage(
                chunk.text,
                pageIndex: pageIndex,
                baseUTF16Offset: chunk.utf16Start,
                knownEntities: finalSnapshot.knownEntities,
                to: &finalWorkspace.anchorIndex
            )

            var combinedDelta = PlotNodeDelta(
                entityPageUpserts: safeStage1Upserts,
                factEvents: effectiveFactEvents,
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
            let snippet = Self.compactLineSnippet(chunk.text, limit: 28)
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
                factsAdded: effectiveFactEvents.count,
                eventsUpdated: stage2Result.delta.episodicEvents.count,
                threadsUpdated: stage2Result.delta.threadEvents.count
            )
        } catch {
            Self.logFailure(error, mode: .fullRescan, stage: "剧情落盘", projectID: projectID)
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
