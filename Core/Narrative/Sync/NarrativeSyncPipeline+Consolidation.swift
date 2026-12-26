import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation

extension NarrativeSyncPipeline {

    static func finalizeSyncBatch(
        chunksCount: Int,
        fullUTF16Length: Int,
        metrics: inout ChunkSyncMetrics,
        session: ProjectSession,
        context: WorldRequestContext,
        onProgress: (@MainActor @Sendable (ManuscriptSyncProgress) -> Void)?
    ) async -> ManuscriptSyncResult {
        if !metrics.newlyCreatedEntityIDs.isEmpty {
            onProgress?(
                ManuscriptSyncProgress(
                    completedChunks: chunksCount,
                    totalChunks: chunksCount,
                    entitiesAdded: metrics.entitiesAdded,
                    eventsUpdated: metrics.eventsUpdated,
                    threadsUpdated: metrics.threadsUpdated,
                    stageLabel: "实体去重"
                )
            )
        }
        let removedDuplicates = await deduplicateNewlyCreatedEntities(
            candidateIDs: metrics.newlyCreatedEntityIDs,
            context: context,
            session: session
        )
        metrics.entitiesAdded = max(0, metrics.entitiesAdded - removedDuplicates)

        await consolidateTouchedEntitiesIfNeeded(
            touchCounts: metrics.entityTouchCounts,
            context: context,
            session: session,
            progress: ManuscriptSyncProgress(
                completedChunks: chunksCount,
                totalChunks: max(chunksCount, 1),
                entitiesAdded: metrics.entitiesAdded,
                eventsUpdated: metrics.eventsUpdated,
                threadsUpdated: metrics.threadsUpdated,
                stageLabel: "整理档案"
            ),
            onProgress: onProgress
        )

        var tailWorkspace = session.narrative.ensureState()
        if tailWorkspace.syncedManuscriptUTF16Offset < fullUTF16Length {
            tailWorkspace.syncedManuscriptUTF16Offset = fullUTF16Length
            session.narrative.noteUpdated(tailWorkspace)
        }

        await PyramidConsolidator.consolidatePyramidIfNeeded(
            context: context,
            session: session
        )

        return ManuscriptSyncResult(
            processedChunks: chunksCount,
            entitiesAdded: metrics.entitiesAdded,
            factsAdded: metrics.factsAdded,
            eventsUpdated: metrics.eventsUpdated,
            threadsUpdated: metrics.threadsUpdated
        )
    }

    private static func deduplicateNewlyCreatedEntities(
        candidateIDs: [String],
        context: WorldRequestContext,
        session: ProjectSession
    ) async -> Int {
        let uniqueCandidateIDs = NarrativeTextUtilities.deduplicatedNonEmptyStrings(candidateIDs)
        guard !uniqueCandidateIDs.isEmpty else { return 0 }
        let candidateIDSet = Set(uniqueCandidateIDs)
        var removedCount = 0

        for kind in [EntityKind.character, .location, .artifact, .lore] {
            if Task.isCancelled { break }
            let workspaceSnapshot = session.narrative.ensureState()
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

            let raw: String
            do {
                raw = try await context.completeStructured(
                    payload.messages,
                    temperature: NarrativeConfig.Sync.dedupeTemperature
                )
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

            var latestWorkspace = session.narrative.ensureState()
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
                session.narrative.noteUpdated(latestWorkspace)
            }
        }
        return removedCount
    }

    /// 条件触发终态实体整理 Pass：清理被反复改写或近况膨胀实体的跨字段重复与过时近况，
    /// 以头节点账本修订补丁落盘，不新增剧情节点，仅更新档案与近况（`episodicEvents` 为空）。
    private static func consolidateTouchedEntitiesIfNeeded(
        touchCounts: [String: Int],
        context: WorldRequestContext,
        session: ProjectSession,
        progress: ManuscriptSyncProgress,
        onProgress: (@MainActor @Sendable (ManuscriptSyncProgress) -> Void)?
    ) async {
        guard !Task.isCancelled else { return }
        let workspaceSnapshot = session.narrative.ensureState()
        let snapshot = workspaceSnapshot.extractionSnapshot()
        let targets = EntityExtractor.entitiesNeedingConsolidation(
            pages: snapshot.knownEntities.filter { !$0.isLocked },
            factsByEntity: snapshot.factsByEntity,
            touchCounts: touchCounts,
            limit: NarrativeConfig.EntityPromptQuota.consolidationEntities
        )
        let factsByEntity = snapshot.factsByEntity
        guard !targets.isEmpty else { return }

        onProgress?(progress)

        let payload = EntityExtractor.buildConsolidationPayload(
            pages: targets,
            factsByEntity: factsByEntity
        )
        let raw: String
        do {
            raw = try await context.completeStructured(
                payload.messages,
                temperature: NarrativeConfig.Sync.dedupeTemperature
            )
        } catch {
            return
        }
        var latestWorkspace = session.narrative.ensureState()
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
            session.narrative.noteUpdated(latestWorkspace)
        }
    }
}
