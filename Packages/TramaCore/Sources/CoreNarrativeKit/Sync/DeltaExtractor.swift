import CoreModelKit
import Foundation

/// 后台增量抽取判定的前一段叙事层级。
public enum SceneNarrativeLayer: String, Codable, Hashable {
    /// 同场客观正文的连续推进。
    case canonOngoing = "canon_ongoing"
    /// 前一场客观戏份已明确收尾并切换至新场景。
    case canonClosed = "canon_closed"
    /// 非现实/主观心理或回忆插曲，不代表当前物理世界已发生的客观改变。
    case subjectiveInsert = "subjective_insert"
}

/// 场景切换与前情衔接信号：在单步抽取时判定是否换场，并保留显式时间锚点。
public struct SceneTransitionSignal: Codable, Hashable {
    public var shifted: Bool
    public var previousLayer: SceneNarrativeLayer
    public var timeAnchor: String
    public var neutralBridge: String

    public var shouldAutoPrune: Bool {
        shifted || previousLayer != .canonOngoing
    }

    public var formattedBridge: String {
        let cleanTime = timeAnchor.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBridge = neutralBridge.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTime.isEmpty && !cleanBridge.isEmpty {
            return "[\(cleanTime)] \(cleanBridge)"
        }
        return cleanBridge.isEmpty ? cleanTime : cleanBridge
    }
}

/// 单步叙事增量抽取结果：除增量载荷外，记录被丢弃的臆断计划条数、无原文引用降权条数与换场信号。
public struct DeltaExtractionResult: Codable, Hashable {
    public var delta: PlotNodeDelta
    public var droppedSpeculativeCount: Int
    public var ungroundedFactCount: Int
    public var sceneTransition: SceneTransitionSignal?

    public init(
        delta: PlotNodeDelta = PlotNodeDelta(),
        droppedSpeculativeCount: Int = 0,
        ungroundedFactCount: Int = 0,
        sceneTransition: SceneTransitionSignal? = nil
    ) {
        self.delta = delta
        self.droppedSpeculativeCount = droppedSpeculativeCount
        self.ungroundedFactCount = ungroundedFactCount
        self.sceneTransition = sceneTransition
    }
}

/// 单步结构化事实与伏笔增量抽取器：
/// 提示词约束后台模型只抽取「已写定正文中确凿发生的变更」，禁止生成未来计划或 TODO，
/// 解析阶段基于 `ExtractionSchema` DTO 与原文 quote 门控决定写入资格与权威等级。
public enum DeltaExtractor {

    public static let speculativeThreadActions: Set<String> = [
        "todo", "plan", "planned", "next_step", "suggestion",
    ]

    public static func buildExtractionPayload(
        excerpt: String,
        leadingContext: String = "",
        knownEntities: [EntityPage],
        existingFactsByEntity: [String: [WorldFactEvent]] = [:],
        existingBeliefsByCharacter: [String: [EpistemicBelief]] = [:],
        activeThreads: [ProspectiveThread],
        activeEvents: [EpisodicEvent] = [],
        recentResolvedEvents: [EpisodicEvent] = []
    ) -> (messages: [LLMMessage], mapping: EntityResolver.ExtractionIDMapping) {
        let scanContext = leadingContext.isEmpty ? excerpt : (leadingContext + "\n" + excerpt)
        let prioritizedEntities = EntityResolver.prioritizeEntitiesByKindQuota(
            knownEntities,
            in: scanContext
        )
        let entityByID = Dictionary(uniqueKeysWithValues: knownEntities.map { ($0.id, $0) })
        let prioritizedEvents = prioritizeActiveEvents(
            activeEvents,
            in: scanContext,
            entityByID: entityByID,
            limit: NarrativeConfig.EntityPromptQuota.activeEvents
        )
        let sortedThreads = activeThreads.sorted { $0.id < $1.id }
        let relevantFacts = EntityExtractor.collectRelevantFacts(
            for: prioritizedEntities,
            existingFactsByEntity: existingFactsByEntity,
            perEntityLimit: NarrativeConfig.EntityPromptQuota.deltaFactsPerEntity
        )
        let relevantBeliefs = collectRelevantBeliefs(
            for: prioritizedEntities,
            existingBeliefsByCharacter: existingBeliefsByCharacter,
            perCharacterLimit: NarrativeConfig.EntityPromptQuota.beliefsPerCharacter
        )
        let mapping = EntityResolver.ExtractionIDMapping.build(
            entities: prioritizedEntities,
            events: prioritizedEvents,
            threads: sortedThreads,
            facts: relevantFacts,
            beliefs: relevantBeliefs
        )

        let systemPrompt = NarrativePromptRegistry.deltaExtractionSystemPrompt

        var lines: [String] = []
        if !prioritizedEntities.isEmpty {
            lines.append("【已知实体与当前近况（优先填写短编号 E1/F1/B1…）】")
            for entity in prioritizedEntities {
                lines.append(
                    contentsOf: formatEntitySummaryLines(
                        entity: entity,
                        mapping: mapping,
                        existingFactsByEntity: existingFactsByEntity,
                        existingBeliefsByCharacter: existingBeliefsByCharacter,
                        includeFacts: true,
                        anchorLimit: NarrativeConfig.EntityPromptQuota.entityAnchorCharacters
                    )
                )
            }
        }
        if !sortedThreads.isEmpty {
            lines.append("【当前未决伏笔（优先填写短编号 T1/T2…）】")
            for thread in sortedThreads {
                lines.append(formatThreadPromptLine(thread: thread, mapping: mapping))
            }
        }
        if !prioritizedEvents.isEmpty {
            lines.append("【进行中关键事件（延续或完结时优先填写短编号 EV1/EV2…）】")
            for event in prioritizedEvents {
                lines.append(formatEventPromptLine(event: event, mapping: mapping, entityByID: entityByID))
            }
        }
        let resolvedRefs = Array(
            recentResolvedEvents.prefix(NarrativeConfig.EntityPromptQuota.recentResolvedEvents)
        )
        if !resolvedRefs.isEmpty {
            lines.append("【近期已完结事件（只读参考，若本段仅为余波或复盘，请勿重开为新事件）】")
            for event in resolvedRefs {
                lines.append(
                    "- [已完结] \(event.title)"
                        + (event.outcome.isEmpty
                            ? ""
                            : "｜结果：\(clippedText(event.outcome, limit: NarrativeConfig.EntityPromptQuota.resolvedEventOutcomeCharacters))")
                )
            }
        }
        appendExcerptLines(to: &lines, leadingContext: leadingContext, excerpt: excerpt, bodyTitle: "本段新增正文（仅从此处抽取变更）")

        return (
            messages: [
                .system(systemPrompt),
                .user(lines.joined(separator: "\n")),
            ],
            mapping: mapping
        )
    }

    /// 阶段 2（剧情事件、角色认知、伏笔与叙事层级）：基于已定型的实体列表抽取剧情推进、信息差与伏笔状态变更。
    public static func buildPlotExtractionPayload(
        excerpt: String,
        leadingContext: String = "",
        knownEntities: [EntityPage],
        existingBeliefsByCharacter: [String: [EpistemicBelief]] = [:],
        activeThreads: [ProspectiveThread],
        activeEvents: [EpisodicEvent] = [],
        recentResolvedEvents: [EpisodicEvent] = []
    ) -> (messages: [LLMMessage], mapping: EntityResolver.ExtractionIDMapping) {
        let scanContext = leadingContext.isEmpty ? excerpt : (leadingContext + "\n" + excerpt)
        let prioritizedEntities = EntityResolver.prioritizeEntitiesByKindQuota(
            knownEntities,
            in: scanContext
        )
        let sortedThreads = activeThreads.sorted { $0.id < $1.id }
        let entityByID = Dictionary(uniqueKeysWithValues: knownEntities.map { ($0.id, $0) })
        let boundedEvents = prioritizeActiveEvents(
            activeEvents,
            in: scanContext,
            entityByID: entityByID,
            limit: NarrativeConfig.EntityPromptQuota.activeEvents
        )
        let relevantBeliefs = collectRelevantBeliefs(
            for: prioritizedEntities,
            existingBeliefsByCharacter: existingBeliefsByCharacter,
            perCharacterLimit: NarrativeConfig.EntityPromptQuota.beliefsPerCharacter
        )
        let mapping = EntityResolver.ExtractionIDMapping.build(
            entities: prioritizedEntities,
            events: boundedEvents,
            threads: sortedThreads,
            beliefs: relevantBeliefs
        )

        let systemPrompt = NarrativePromptRegistry.plotExtractionSystemPrompt

        var lines: [String] = []
        if !prioritizedEntities.isEmpty {
            lines.append("【已定型实体与当前认知（填写短编号 E1/B1…）】")
            for entity in prioritizedEntities {
                lines.append(
                    contentsOf: formatEntitySummaryLines(
                        entity: entity,
                        mapping: mapping,
                        existingFactsByEntity: [:],
                        existingBeliefsByCharacter: existingBeliefsByCharacter,
                        includeFacts: false,
                        anchorLimit: NarrativeConfig.EntityPromptQuota.plotEntityAnchorCharacters
                    )
                )
            }
        }
        if !boundedEvents.isEmpty {
            lines.append("【进行中关键事件（延续或收束时填写短编号 EV1/EV2…）】")
            for event in boundedEvents {
                lines.append(formatEventPromptLine(event: event, mapping: mapping, entityByID: entityByID))
            }
        }
        let resolvedRefs = Array(
            recentResolvedEvents.prefix(NarrativeConfig.EntityPromptQuota.recentResolvedEvents)
        )
        if !resolvedRefs.isEmpty {
            lines.append("【近期已完结事件（只读参考，若本段仅为余波或复盘，请勿重开为新事件）】")
            for event in resolvedRefs {
                lines.append(
                    "- [已完结] \(event.title)"
                        + (event.outcome.isEmpty
                            ? ""
                            : "｜结果：\(clippedText(event.outcome, limit: NarrativeConfig.EntityPromptQuota.resolvedEventOutcomeCharacters))")
                )
            }
        }
        if !sortedThreads.isEmpty {
            lines.append("【当前未决伏笔（填写短编号 T1/T2…）】")
            for thread in sortedThreads {
                lines.append(formatThreadPromptLine(thread: thread, mapping: mapping))
            }
        }

        appendExcerptLines(to: &lines, leadingContext: leadingContext, excerpt: excerpt, bodyTitle: "本段新增正文（仅从此处抽取剧情与认知变化）")

        return (
            messages: [
                .system(systemPrompt),
                .user(lines.joined(separator: "\n")),
            ],
            mapping: mapping
        )
    }

    public static func parsePlotDelta(
        from raw: String,
        excerpt: String,
        nodeID: String,
        pageIndex: Int = 0,
        baseUTF16Offset: Int = 0,
        knownEntities: [EntityPage] = [],
        existingBeliefsByCharacter: [String: [EpistemicBelief]] = [:],
        activeEvents: [EpisodicEvent] = [],
        idMapping: EntityResolver.ExtractionIDMapping? = nil,
        now: Date = Date()
    ) throws -> DeltaExtractionResult {
        let dto = try ExtractionSchema.decode(
            ExtractionSchema.DeltaResponseDTO.self,
            from: raw,
            invalidMessage: "无法解析为剧情 JSON 字典"
        )

        var droppedSpeculativeCount = dto.speculativeCount
        if !dto.hasAnyPlotKey && droppedSpeculativeCount == 0 {
            throw StructuredOutputParseError.invalidStructure("缺少 events / beliefs / threads / scene_card 字段")
        }

        let entityLookup = EntityResolver.EntityLookupIndex(pages: knownEntities)
        let shouldResolveEntities = !knownEntities.isEmpty || !(idMapping?.isEmpty ?? true)
        let parsingContext = DeltaParsingContext(
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            entityLookup: entityLookup,
            idMapping: idMapping,
            newEntityRefs: [:],
            shouldResolveEntities: shouldResolveEntities,
            now: now
        )

        var epistemicBeliefs = parseBeliefItems(
            dto.beliefs,
            existingBeliefsByCharacter: existingBeliefsByCharacter,
            context: parsingContext,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )
        epistemicBeliefs.append(
            contentsOf: parseNegatedBeliefIDs(
                dto.negatedBeliefIDs,
                nodeID: nodeID,
                existingBeliefsByCharacter: existingBeliefsByCharacter,
                idMapping: idMapping,
                now: now
            )
        )
        let threadEvents = parseThreadItems(
            dto.threads,
            context: parsingContext,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )
        let episodicEvents = parseEventItems(
            dto.events,
            activeEvents: activeEvents,
            context: parsingContext,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )

        let transition = parseSceneTransition(from: dto.sceneTransition)
        let effectiveEvents = transition?.previousLayer == .subjectiveInsert ? [] : episodicEvents
        let patch: NarrativePyramidPatch? = dto.sceneCard.isEmpty
            ? nil
            : NarrativePyramidPatch(addedRecentSceneCards: [dto.sceneCard])

        let delta = PlotNodeDelta(
            epistemicBeliefs: epistemicBeliefs,
            threadEvents: threadEvents,
            episodicEvents: effectiveEvents,
            pyramidPatch: patch
        )
        return DeltaExtractionResult(
            delta: delta,
            droppedSpeculativeCount: droppedSpeculativeCount,
            ungroundedFactCount: 0,
            sceneTransition: transition
        )
    }

    public static func parseDelta(
        from raw: String,
        excerpt: String,
        nodeID: String,
        pageIndex: Int = 0,
        baseUTF16Offset: Int = 0,
        knownEntities: [EntityPage] = [],
        existingFactsByEntity: [String: [WorldFactEvent]] = [:],
        existingBeliefsByCharacter: [String: [EpistemicBelief]] = [:],
        activeEvents: [EpisodicEvent] = [],
        idMapping: EntityResolver.ExtractionIDMapping? = nil,
        now: Date = Date()
    ) throws -> DeltaExtractionResult {
        let dto = try ExtractionSchema.decode(
            ExtractionSchema.DeltaResponseDTO.self,
            from: raw,
            invalidMessage: "无法解析为 JSON 字典"
        )

        var droppedSpeculativeCount = dto.speculativeCount
        if !dto.hasAnyDeltaKey && droppedSpeculativeCount == 0 {
            throw StructuredOutputParseError.invalidStructure("缺少 facts / beliefs / threads / scene_card 字段")
        }

        let context = parseDeltaEntityContext(
            dto: dto,
            excerpt: excerpt,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            knownEntities: knownEntities,
            idMapping: idMapping,
            now: now,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )

        let parsingContext = DeltaParsingContext(
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            entityLookup: context.entityLookup,
            idMapping: idMapping,
            newEntityRefs: context.newEntityRefs,
            shouldResolveEntities: context.shouldResolveEntities,
            now: now
        )

        var ungroundedCount = 0
        let factEvents = parseFactStage(
            dto: dto,
            existingFactsByEntity: existingFactsByEntity,
            parsingContext: parsingContext,
            ungroundedCount: &ungroundedCount
        )
        let epistemicBeliefs = parseBeliefStage(
            dto: dto,
            existingBeliefsByCharacter: existingBeliefsByCharacter,
            parsingContext: parsingContext,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )
        let threadEvents = parseThreadItems(
            dto.threads,
            context: parsingContext,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )
        let episodicEvents = parseEventItems(
            dto.events,
            activeEvents: activeEvents,
            context: parsingContext,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )

        let patch: NarrativePyramidPatch? = dto.sceneCard.isEmpty
            ? nil
            : NarrativePyramidPatch(addedRecentSceneCards: [dto.sceneCard])
        let transition = parseSceneTransition(from: dto.sceneTransition)
        let isSubjective = transition?.previousLayer == .subjectiveInsert

        return DeltaExtractionResult(
            delta: PlotNodeDelta(
                entityPageUpserts: context.newEntityPages,
                factEvents: isSubjective ? [] : factEvents,
                epistemicBeliefs: epistemicBeliefs,
                threadEvents: threadEvents,
                episodicEvents: isSubjective ? [] : episodicEvents,
                pyramidPatch: patch
            ),
            droppedSpeculativeCount: droppedSpeculativeCount,
            ungroundedFactCount: ungroundedCount,
            sceneTransition: transition
        )
    }

    private struct DeltaEntityContext {
        let newEntityPages: [EntityPage]
        let newEntityRefs: [String: EntityPage]
        let entityLookup: EntityResolver.EntityLookupIndex
        let shouldResolveEntities: Bool
    }

    private static func parseDeltaEntityContext(
        dto: ExtractionSchema.DeltaResponseDTO,
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        knownEntities: [EntityPage],
        idMapping: EntityResolver.ExtractionIDMapping?,
        now: Date,
        droppedSpeculativeCount: inout Int
    ) -> DeltaEntityContext {
        let extraction = EntityExtractor.upsertNewEntitiesForPlot(
            dto.newEntities,
            excerpt: excerpt,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            knownEntities: knownEntities,
            idMapping: idMapping,
            now: now
        )
        droppedSpeculativeCount += extraction.droppedCount

        var mergedCatalog = Dictionary(uniqueKeysWithValues: knownEntities.map { ($0.id, $0) })
        for upsert in extraction.upserts {
            mergedCatalog[upsert.id] = upsert
        }
        return DeltaEntityContext(
            newEntityPages: extraction.upserts,
            newEntityRefs: extraction.newEntityRefs,
            entityLookup: EntityResolver.EntityLookupIndex(pages: Array(mergedCatalog.values)),
            shouldResolveEntities: !knownEntities.isEmpty
                || !extraction.upserts.isEmpty
                || !(idMapping?.isEmpty ?? true)
        )
    }

    private static func parseFactStage(
        dto: ExtractionSchema.DeltaResponseDTO,
        existingFactsByEntity: [String: [WorldFactEvent]],
        parsingContext: DeltaParsingContext,
        ungroundedCount: inout Int
    ) -> [WorldFactEvent] {
        var facts = parseFactItems(
            dto.facts,
            context: parsingContext,
            ungroundedCount: &ungroundedCount
        )
        facts.append(
            contentsOf: EntityExtractor.parseNegatedFactIDs(
                dto.negatedFactIDs,
                nodeID: parsingContext.nodeID,
                existingFactsByEntity: existingFactsByEntity,
                idMapping: parsingContext.idMapping,
                now: parsingContext.now
            )
        )
        return facts
    }

    private static func parseBeliefStage(
        dto: ExtractionSchema.DeltaResponseDTO,
        existingBeliefsByCharacter: [String: [EpistemicBelief]],
        parsingContext: DeltaParsingContext,
        droppedSpeculativeCount: inout Int
    ) -> [EpistemicBelief] {
        var beliefs = parseBeliefItems(
            dto.beliefs,
            existingBeliefsByCharacter: existingBeliefsByCharacter,
            context: parsingContext,
            droppedSpeculativeCount: &droppedSpeculativeCount
        )
        beliefs.append(
            contentsOf: parseNegatedBeliefIDs(
                dto.negatedBeliefIDs,
                nodeID: parsingContext.nodeID,
                existingBeliefsByCharacter: existingBeliefsByCharacter,
                idMapping: parsingContext.idMapping,
                now: parsingContext.now
            )
        )
        return beliefs
    }

    // MARK: - 提示词行格式化复用

    private static func formatEntitySummaryLines(
        entity: EntityPage,
        mapping: EntityResolver.ExtractionIDMapping,
        existingFactsByEntity: [String: [WorldFactEvent]],
        existingBeliefsByCharacter: [String: [EpistemicBelief]],
        includeFacts: Bool,
        anchorLimit: Int
    ) -> [String] {
        var lines: [String] = []
        let shortID = mapping.entities.shortID(for: entity.id) ?? entity.id
        let aliasText = entity.aliases.isEmpty
            ? ""
            : "（别名：" + entity.aliases.joined(separator: "、") + "）"
        let anchorSource = !entity.identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? entity.identity
            : entity.summary
        let clippedAnchor = clippedText(anchorSource, limit: anchorLimit)
        let anchorSuffix = clippedAnchor.isEmpty ? "" : "：\(clippedAnchor)"
        lines.append("- \(shortID) | \(entity.name)\(aliasText) [\(entity.kind.rawValue)]\(anchorSuffix)")

        if includeFacts {
            let entityFacts = (existingFactsByEntity[entity.id] ?? [])
                .filter { !$0.isRetracted }
                .sorted { lhs, rhs in
                    if lhs.attribute != rhs.attribute { return lhs.attribute < rhs.attribute }
                    return lhs.id < rhs.id
                }
                .prefix(NarrativeConfig.EntityPromptQuota.deltaFactsPerEntity)
            if !entityFacts.isEmpty {
                let factTokens = entityFacts.map { fact in
                    let fShort = mapping.facts.shortID(for: fact.id) ?? fact.id
                    return "\(fShort)[\(fact.attribute)]=\(fact.value)"
                }
                lines.append("  当前近况：" + factTokens.joined(separator: "；"))
            }
        }

        if entity.kind == .character {
            let entityBeliefs = sortedActiveBeliefs(
                existingBeliefsByCharacter[entity.id] ?? [],
                limit: NarrativeConfig.EntityPromptQuota.beliefsPerCharacter
            )
            if !entityBeliefs.isEmpty {
                let beliefTokens = entityBeliefs.map { belief in
                    let bShort = mapping.beliefs.shortID(for: belief.id) ?? belief.id
                    let tag = belief.knowsSecret ? "已知情" : "盲区/误认"
                    return "\(bShort)[\(belief.topic)]=\(belief.believedTruth)（\(tag)）"
                }
                lines.append("  当前认知：" + beliefTokens.joined(separator: "；"))
            }
        }
        return lines
    }

    private static func formatThreadPromptLine(
        thread: ProspectiveThread,
        mapping: EntityResolver.ExtractionIDMapping
    ) -> String {
        let shortID = mapping.threads.shortID(for: thread.id) ?? thread.id
        var detailParts: [String] = []
        let cue = thread.activationCue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cue.isEmpty {
            detailParts.append("触发线索：\(cue)")
        }
        if let quoteRaw = thread.evidenceAnchors.last?.quote.trimmingCharacters(in: .whitespacesAndNewlines),
           !quoteRaw.isEmpty {
            detailParts.append(
                "埋设依据：\(clippedText(quoteRaw, limit: NarrativeConfig.EntityPromptQuota.threadEvidenceCharacters))"
            )
        }
        let suffix = detailParts.isEmpty ? "" : "（" + detailParts.joined(separator: "；") + "）"
        return "- \(shortID) [\(thread.state.rawValue)/\(thread.recurrence.rawValue)]: \(thread.goal)\(suffix)"
    }

    private static func formatEventPromptLine(
        event: EpisodicEvent,
        mapping: EntityResolver.ExtractionIDMapping,
        entityByID: [String: EntityPage]
    ) -> String {
        let shortID = mapping.events.shortID(for: event.id) ?? event.id
        var header = "- \(shortID)"
        let cleanArc = event.arcTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanArc.isEmpty { header += " [\(cleanArc)]" }
        let cleanScene = event.scene.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanScene.isEmpty { header += "（\(cleanScene)）" }
        header += ": \(event.title)"
        var details: [String] = []
        let participants = event.participantEntityIDs.compactMap { entityByID[$0]?.name }
        if !participants.isEmpty {
            details.append("参与：" + participants.joined(separator: "、"))
        }
        let cleanCause = clippedText(event.cause, limit: NarrativeConfig.EventPromptClip.cause)
        if !cleanCause.isEmpty { details.append("起因：\(cleanCause)") }
        let cleanDev = clippedText(event.development, limit: NarrativeConfig.EventPromptClip.development)
        if !cleanDev.isEmpty { details.append("经过：\(cleanDev)") }
        return details.isEmpty ? header : header + "｜" + details.joined(separator: "｜")
    }

    private static func appendExcerptLines(
        to lines: inout [String],
        leadingContext: String,
        excerpt: String,
        bodyTitle: String
    ) {
        let cleanLeading = leadingContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanLeading.isEmpty {
            lines.append("【前情参考（只读，仅用于确认人称指代与承接上文，禁止重复抽取旧事实或旧事件）】")
            lines.append(cleanLeading)
            lines.append("【\(bodyTitle)】")
            lines.append(excerpt)
        } else {
            lines.append("【本段新增正文】")
            lines.append(excerpt)
        }
    }

    private static func clippedText(_ raw: String, limit: Int) -> String {
        let clean = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: "；")
        guard clean.count > limit, limit > 0 else { return clean }
        return String(clean.prefix(limit)) + "…"
    }
}
