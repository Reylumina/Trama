import Foundation

extension ManuscriptSyncEngine {

    static func finalizeSyncBatch(
        chunksCount: Int,
        fullUTF16Length: Int,
        metrics: inout ChunkSyncMetrics,
        session: ProjectSession,
        store: AppStore,
        provider: ProviderSetting,
        client: any LLMClient,
        onProgress: (@MainActor (ManuscriptSyncProgress) -> Void)?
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
            client: client,
            provider: provider,
            session: session,
            store: store
        )
        metrics.entitiesAdded = max(0, metrics.entitiesAdded - removedDuplicates)

        await consolidateTouchedEntitiesIfNeeded(
            touchCounts: metrics.entityTouchCounts,
            client: client,
            provider: provider,
            session: session,
            store: store,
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
            processedChunks: chunksCount,
            entitiesAdded: metrics.entitiesAdded,
            factsAdded: metrics.factsAdded,
            eventsUpdated: metrics.eventsUpdated,
            threadsUpdated: metrics.threadsUpdated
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
        progress: ManuscriptSyncProgress,
        onProgress: (@MainActor @Sendable (ManuscriptSyncProgress) -> Void)?
    ) async {
        guard !Task.isCancelled else { return }
        let workspaceSnapshot = session.ensureNarrativeState()
        let snapshot = workspaceSnapshot.extractionSnapshot()
        let targets = EntityExtractor.entitiesNeedingConsolidation(
            pages: snapshot.knownEntities.filter { !$0.isLocked },
            factsByEntity: snapshot.factsByEntity,
            touchCounts: touchCounts,
            limit: 12
        )
        let factsByEntity = snapshot.factsByEntity
        guard !targets.isEmpty else { return }

        onProgress?(progress)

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
    static func completeWithBackoff(
        client: any LLMClient,
        request: LLMRequest,
        maxAttempts: Int = 3
    ) async throws -> String {
        var attempt = 0
        var delayMs = 1_500
        while true {
            attempt += 1
            do {
                return try await client.complete(request)
            } catch {
                if error.isLLMCancellation || attempt >= maxAttempts || !isTransientRetryable(error) {
                    throw error
                }
                try await Task.sleep(for: .milliseconds(delayMs))
                delayMs = min(delayMs * 2, 12_000)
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
