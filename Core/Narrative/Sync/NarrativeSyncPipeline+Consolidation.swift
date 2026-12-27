import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation

extension NarrativeSyncPipeline {

    func finalizeSyncBatch(
        chunksCount: Int,
        fullUTF16Length: Int,
        metrics: inout ChunkSyncMetrics,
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
            candidateIDs: metrics.newlyCreatedEntityIDs
        )
        metrics.entitiesAdded = max(0, metrics.entitiesAdded - removedDuplicates)

        await consolidateTouchedEntitiesIfNeeded(
            touchCounts: metrics.entityTouchCounts,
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

    private func deduplicateNewlyCreatedEntities(
        candidateIDs: [String]
    ) async -> Int {
        let uniqueCandidateIDs = NarrativeText.deduplicatedNonEmptyStrings(candidateIDs)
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
                Self.logFailure(error, mode: .fullRescan, stage: "实体去重", projectID: projectID)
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

    private func consolidateTouchedEntitiesIfNeeded(
        touchCounts: [String: Int],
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

        let targetsByID = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0) })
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
            if !error.isLLMCancellation {
                Self.logFailure(error, mode: .fullRescan, stage: "整理档案", projectID: projectID)
            }
            return
        }
        var latestWorkspace = session.narrative.ensureState()
        let headID = latestWorkspace.storyGraph.headNodeID
        guard !Task.isCancelled,
              var consolidationDelta = try? EntityExtractor.parseConsolidationResult(
                  from: raw,
                  targetPages: targets,
                  factsByEntity: factsByEntity,
                  idMapping: payload.mapping,
                  nodeID: headID
              ),
              !consolidationDelta.isEmpty else {
            return
        }

        consolidationDelta.entityPageReplacements = consolidationDelta.entityPageReplacements.filter { replacement in
            guard let before = targetsByID[replacement.id],
                  let current = latestWorkspace.entityPages[replacement.id],
                  !current.isLocked else {
                return false
            }
            return current == before
        }
        guard !consolidationDelta.isEmpty else { return }

        if (try? latestWorkspace.amendHeadLedger(consolidationDelta)) != nil {
            session.narrative.noteUpdated(latestWorkspace)
        }
    }
}
