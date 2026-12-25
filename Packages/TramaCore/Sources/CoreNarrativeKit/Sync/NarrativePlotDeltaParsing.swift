import Foundation

extension DeltaExtractor {

    public static func parseThreadItems(
        _ rawThreads: [ExtractionSchema.ThreadItemDTO],
        context: DeltaParsingContext,
        droppedSpeculativeCount: inout Int
    ) -> [ProspectiveThreadEvent] {
        var threadEvents: [ProspectiveThreadEvent] = []
        for (idx, item) in rawThreads.enumerated() {
            if speculativeThreadActions.contains(item.action) {
                droppedSpeculativeCount += 1
                continue
            }
            guard !item.threadID.isEmpty, let kind = parseThreadAction(item.action) else {
                continue
            }
            let shortToken = EntityResolver.parseShortIDToken(item.threadID, prefix: "T")
            let threadID = shortToken.flatMap {
                context.idMapping?.threads.realID(for: $0)
            } ?? item.threadID
            let recurrence: RecurrenceKind? = item.recurrence.isEmpty
                ? nil
                : (item.recurrence == "recurring" ? .recurring : .once)

            let resolvedRelatedIDs = resolveEntityIDList(
                item.relatedEntityIDs,
                shouldResolve: context.shouldResolveEntities,
                lookup: context.entityLookup,
                mapping: context.idMapping,
                newEntityRefs: context.newEntityRefs
            )

            let anchor = verifiedAnchor(
                quote: item.quote,
                in: context.excerpt,
                pageIndex: context.pageIndex,
                baseUTF16Offset: context.baseUTF16Offset
            )
            let authority: AuthorityRank = anchor != nil ? .canonProseQuote : .inferredByAI

            threadEvents.append(
                ProspectiveThreadEvent(
                    id: "\(context.nodeID)_thread_\(idx)_\(threadID)",
                    threadID: threadID,
                    kind: kind,
                    goal: item.goal,
                    activationCue: item.activationCue,
                    recurrence: recurrence,
                    relatedEntityIDs: resolvedRelatedIDs,
                    evidenceAnchor: anchor,
                    authority: authority,
                    nodeID: context.nodeID,
                    createdAt: context.now
                )
            )
        }
        return threadEvents
    }

    public static func parseSceneTransition(from raw: ExtractionSchema.SceneTransitionDTO?) -> SceneTransitionSignal? {
        guard let raw else { return nil }
        let previousLayer: SceneNarrativeLayer
        switch raw.previousLayer {
        case "canon_closed":
            previousLayer = .canonClosed
        case "subjective_insert":
            previousLayer = .subjectiveInsert
        default:
            previousLayer = .canonOngoing
        }
        if !raw.shifted && previousLayer == .canonOngoing && raw.timeAnchor.isEmpty && raw.neutralBridge.isEmpty {
            return nil
        }
        return SceneTransitionSignal(
            shifted: raw.shifted,
            previousLayer: previousLayer,
            timeAnchor: raw.timeAnchor,
            neutralBridge: raw.neutralBridge
        )
    }

    public static func prioritizeActiveEvents(
        _ events: [EpisodicEvent],
        in scanText: String,
        entityByID: [String: EntityPage],
        limit: Int = 12
    ) -> [EpisodicEvent] {
        guard !events.isEmpty, limit > 0 else { return [] }
        let scored = events.map { event -> (event: EpisodicEvent, score: Int) in
            var score = 0
            if !scanText.isEmpty {
                for entityID in event.participantEntityIDs {
                    if let page = entityByID[entityID],
                       EntityResolver.isEntityMentioned(page, in: scanText) {
                        score += 3
                    }
                }
                let textTokens = [event.title, event.scene, event.arcTitle]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { $0.count >= 2 }
                if textTokens.contains(where: { scanText.localizedCaseInsensitiveContains($0) }) {
                    score += 2
                }
            }
            return (event, score)
        }
        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.event.updatedAt != rhs.event.updatedAt { return lhs.event.updatedAt > rhs.event.updatedAt }
                return lhs.event.id < rhs.event.id
            }
            .prefix(limit)
            .map(\.event)
    }

    public static func parseNewEntityItems(
        _ rawEntities: [ExtractionSchema.EntityItemDTO],
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        knownEntities: [EntityPage],
        idMapping: EntityResolver.ExtractionIDMapping?,
        now: Date
    ) -> (upserts: [EntityPage], newEntityRefs: [String: EntityPage], droppedCount: Int) {
        EntityExtractor.upsertNewEntitiesForPlot(
            rawEntities,
            excerpt: excerpt,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            knownEntities: knownEntities,
            idMapping: idMapping,
            now: now
        )
    }

    public static func parseEventItems(
        _ rawEvents: [ExtractionSchema.EventItemDTO],
        activeEvents: [EpisodicEvent],
        context: DeltaParsingContext,
        droppedSpeculativeCount: inout Int
    ) -> [EpisodicEvent] {
        guard !rawEvents.isEmpty else { return [] }

        var activeEventsByID: [String: EpisodicEvent] = [:]
        var activeEventsByLowerTitle: [String: EpisodicEvent] = [:]
        for event in activeEvents {
            activeEventsByID[event.id] = event
            let lower = event.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !lower.isEmpty, activeEventsByLowerTitle[lower] == nil {
                activeEventsByLowerTitle[lower] = event
            }
        }

        var events: [EpisodicEvent] = []
        for (idx, item) in rawEvents.enumerated() {
            guard !item.title.isEmpty else { continue }
            let shortToken = EntityResolver.parseShortIDToken(item.id, prefix: "EV")
            let mappedEventID = shortToken.flatMap {
                context.idMapping?.events.realID(for: $0)
            } ?? ""
            let existing: EpisodicEvent? = (!mappedEventID.isEmpty ? activeEventsByID[mappedEventID] : nil)
                ?? (!item.id.isEmpty ? activeEventsByID[item.id] : nil)
                ?? activeEventsByLowerTitle[item.title.lowercased()]

            let anchor = verifiedAnchor(
                quote: item.quote,
                in: context.excerpt,
                pageIndex: context.pageIndex,
                baseUTF16Offset: context.baseUTF16Offset
            )
            let matchesTitle = !context.excerpt.isEmpty && context.excerpt.localizedCaseInsensitiveContains(item.title)
            // 无论新建还是延续旧事件，均须命中原文 quote 或正文包含标题，防止无凭据污染已有事件。
            guard anchor != nil || matchesTitle else {
                droppedSpeculativeCount += 1
                continue
            }

            let status: EpisodicEventStatus = item.status == "resolved" ? .resolved : .ongoing

            // 事件参与者严格限定 .character，防止地点/物件/世界观混入人物参与表。
            let participantIDs = resolveEntityIDList(
                item.participants,
                expectedKind: .character,
                shouldResolve: context.shouldResolveEntities,
                lookup: context.entityLookup,
                mapping: context.idMapping,
                newEntityRefs: context.newEntityRefs
            ) ?? []

            // 未命中已有事件时一律本地生成确定性 ID，禁止采纳模型自由填写的未知 ID 导致跨段撞车。
            let resolvedID = existing?.id
                ?? makeDeterministicItemID(nodeID: context.nodeID, prefix: "evt", index: idx, seed: item.title)
            let authority: AuthorityRank = anchor != nil ? .canonProseQuote : .inferredByAI
            let firstSeenOffset = existing?.firstSeenUTF16Offset ?? anchor?.utf16Start ?? context.baseUTF16Offset

            events.append(
                EpisodicEvent(
                    id: resolvedID,
                    title: existing?.title ?? item.title,
                    arcTitle: item.arc,
                    scene: item.scene,
                    participantEntityIDs: participantIDs,
                    cause: item.cause,
                    development: item.development,
                    outcome: item.outcome,
                    status: status,
                    authority: authority,
                    quoteAnchor: anchor,
                    firstSeenUTF16Offset: firstSeenOffset,
                    nodeID: context.nodeID,
                    updatedAt: context.now
                )
            )
        }
        return events
    }

    private static func parseThreadAction(_ raw: String) -> ProspectiveThreadEvent.Kind? {
        switch raw {
        case "plant": return .plant
        case "ready": return .promoteReady
        case "enacted": return .markEnacted
        case "satisfied": return .markSatisfied
        case "invalidated": return .invalidate
        case "update": return .updateMetadata
        default: return nil
        }
    }
}
