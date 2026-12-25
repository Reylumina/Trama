import Foundation

/// 档案提取器：从正文末尾或指定片区增量提取、更新四类档案（人物、地点、物件、世界观），
/// 通过强校验实体解析与 `ExtractionSchema` DTO 对齐合并，并保留 `isLocked` 人工锁定档案。
enum EntityExtractor {

    static func buildExtractionPayload(
        manuscriptTail: String,
        leadingContext: String = "",
        existingPages: [EntityPage],
        existingFactsByEntity: [String: [WorldFactEvent]] = [:],
        targetKind: EntityKind? = nil,
        includeFacts: Bool = false
    ) -> (messages: [LLMMessage], mapping: EntityResolver.ExtractionIDMapping) {
        let kindScopeInstruction: String
        if let targetKind {
            kindScopeInstruction = "本次只需重点提取并完善分类为 `\(targetKind.rawValue)`（\(targetKind.displayName)）的条目。"
        } else {
            kindScopeInstruction = "请区分正文中活跃的四类档案：`character`（人物）、`location`（地点）、`artifact`（物件）与 `lore`（世界观）。"
        }

        let scanText = leadingContext.isEmpty ? manuscriptTail : (leadingContext + "\n" + manuscriptTail)
        let relevantPages = EntityResolver.prioritizeEntitiesByKindQuota(
            existingPages,
            in: scanText,
            targetKind: targetKind
        )
        let relevantFacts = collectRelevantFacts(
            for: relevantPages,
            existingFactsByEntity: existingFactsByEntity,
            perEntityLimit: NarrativeConfig.EntityPromptQuota.factsPerEntity
        )
        let mapping = EntityResolver.ExtractionIDMapping.build(
            entities: relevantPages,
            facts: relevantFacts
        )

        let schemaLine: String
        let factsInstruction: String
        if includeFacts {
            schemaLine = #"{"entities":[{"id":"","changed":true,"kind":"character|location|artifact|lore","name":"","aliases":[""],"trigger_keywords":[""],"activation_mode":"mentioned|always","identity":"","summary":"","voice_profile":"","hard_boundaries":[""]}],"facts":[{"entity_id":"","attribute":"","value":"","quote":"","retracted":false}],"negated_fact_ids":[""]}"#
            factsInstruction = """
            7. `facts` 仅记录「本段待提取正文」中明确发生的持久化状态变化，属性键 `attribute` 必须严格选用以下规范英文键：
               - `character`：`location`（当前位置）、`possession` 或 `possession:<物件>`（持有物）、`condition`（伤势/身体/情绪）、`goal`（当前目标）、`status`（当前处境）、`relation:<对象名>`（对某人的关系态度）；
               - `location`：`layout`、`atmosphere`、`access`、`status`；
               - `artifact`：`owner`、`location`、`capability`、`cost`、`status`；
               - `lore`：`rule`、`faction`、`history`、`exception`、`status`。
               严禁把推门、倒茶、质问、转身等瞬时动作、修辞比喻或单句试探话术写入 `facts`。
            8. 每条 `facts` 的 `entity_id` 必须填已有实体短编号（如 `"E1"`）或本轮新建实体的 `"NEW:实体名"`，并附上本段正文逐字短引用 `quote`；无精确状态变化时返回 `[]`。
            9. 若本段正文明确推翻、完成或使下方「当前近况」中的某条记录失效（如已离开旧地点、旧目标已完成、物件已交出），请将对应短编号填入 `negated_fact_ids`（如 `["F1"]`）。
            """
        } else {
            schemaLine = #"{"entities":[{"id":"","changed":true,"kind":"character|location|artifact|lore","name":"","aliases":[""],"trigger_keywords":[""],"activation_mode":"mentioned|always","identity":"","summary":"","voice_profile":"","hard_boundaries":[""]}]}"#
            factsInstruction = ""
        }

        let systemPrompt = """
        【任务】
        从「本段待提取正文」中提取并更新四类设定档案\(includeFacts ? "及持久化动态事实" : "")。\(kindScopeInstruction)

        【输出格式】
        仅返回严格 JSON 对象（不输出解释文字或额外键名）：
        \(schemaLine)

        【分类与字段定义（各字段分工独立，禁止互相抄写）】
        - `character`（人物）：有自主行动或视角的角色。`identity` 写核心身份、职务与立场；`summary` 只写稳定性格、价值观与长期背景（不写当前位置、瞬时动作或单场处境）；`voice_profile` 写说话口吻与用词习惯；`hard_boundaries` 写人物底线与不可违背的原则。
        - `location`（地点）：具体物理场所。`identity` 写位置与所属区域；`summary` 写相对稳定的空间布局与环境特色；`hard_boundaries` 写地形或准入限制；`voice_profile` 留空。
        - `artifact`（物件）：可持有或使用的道具、信物与器物。`identity` 写归属或来历；`summary` 写外观特征与核心用途；`hard_boundaries` 写触发条件、代价或损耗限制；`voice_profile` 留空。
        - `lore`（世界观）：世界内的力量体系、宗门势力、社会制度、历史事件或自然法则（不得将戏外作者写作规范归入 `lore`）。`identity` 写所属类别；`summary` 写机制与内容；`hard_boundaries` 写不可违背的规则与例外；`trigger_keywords` 填正文中能触发该词条的关键词（不重复名称本身）；仅作用于全局的基础铁律设 `activation_mode` 为 `"always"`，其余保持 `"mentioned"`。

        【硬性约束】
        1. 引用已有档案时，必须在 `id` 填写对应短编号（如 `"E1"`）并确认 `name` 与该档案一致，严禁把不同人物合并到同一短编号。若档案无需修改，设 `"changed": false` 或省略；仅在出现持久性设定变化或新信息时设 `"changed": true`，对有变化的字段输出融合旧信息后的完整精炼快照，未变化字段留空 `""`。
        2. 严禁跨分类复用同名档案（如同名地点与势力须分别建档）。
        3. 严禁把无归属泛称或临时称谓（如「师父」「掌柜」「小二」「侍卫」「黑衣人」「少年」「老者」「哥哥」「医生」「警官」「路人」）单独建档或写入任何实体的 `aliases`。
        4. 本段新出现且有明确专名的重要实体可新建档案（`id` 留空，`"changed": true`），内容必须严格依据「本段待提取正文」，不得重复新建仅出现在只读前情中的实体，也不得臆造。
        5. `summary` 控制在 1 至 3 句凝练概括（不超过 180 字）；非 `character` 分类禁止填写 `voice_profile`。
        6. 若某类无新增或变化，对应数组返回 `[]`。
        \(factsInstruction)
        """

        var userLines: [String] = []
        if !relevantPages.isEmpty {
            userLines.append("【现有档案（对照完整现状决定是否需要变更，引用请填短编号 E1/F1…）】")
            for page in relevantPages {
                userLines.append(
                    contentsOf: formatExistingPagePromptLines(
                        page: page,
                        facts: existingFactsByEntity[page.id] ?? [],
                        mapping: mapping
                    )
                )
            }
        }
        let cleanLeading = leadingContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanLeading.isEmpty {
            userLines.append("【前情参考（只读，仅用于确认人称指代与承接上文，禁止重复抽取）】")
            userLines.append(cleanLeading)
            userLines.append("【本段待提取正文】")
            userLines.append(manuscriptTail)
        } else {
            userLines.append("【正文参考片段】")
            userLines.append(manuscriptTail)
        }

        return (
            messages: [
                .system(systemPrompt),
                .user(userLines.joined(separator: "\n")),
            ],
            mapping: mapping
        )
    }

    static func parseEntitiesAndFacts(
        from raw: String,
        excerpt: String,
        nodeID: String,
        pageIndex: Int = 0,
        baseUTF16Offset: Int = 0,
        existingPages: [EntityPage],
        existingFactsByEntity: [String: [WorldFactEvent]] = [:],
        targetKind: EntityKind? = nil,
        idMapping: EntityResolver.ExtractionIDMapping? = nil,
        now: Date = Date()
    ) throws -> (
        upserts: [EntityPage],
        factEvents: [WorldFactEvent],
        added: Int,
        updated: Int,
        ungroundedFactCount: Int
    ) {
        let dto = try ExtractionSchema.decode(
            ExtractionSchema.EntityExtractionResponseDTO.self,
            from: raw,
            invalidMessage: "无法解析为设定 JSON 字典"
        )
        guard dto.hasEntitiesKey else {
            throw DeltaParseError.invalidStructure("缺少 entities 数组字段")
        }

        let entityResult = applyEntityItems(
            dto.entities,
            existingPages: existingPages,
            targetKind: targetKind,
            idMapping: idMapping,
            groundingText: excerpt,
            now: now
        )

        var mergedCatalog = Dictionary(uniqueKeysWithValues: existingPages.map { ($0.id, $0) })
        for upsert in entityResult.upserts {
            mergedCatalog[upsert.id] = upsert
        }
        let lookupIndex = EntityResolver.EntityLookupIndex(pages: Array(mergedCatalog.values))
        var newEntityRefs: [String: EntityPage] = [:]
        for page in entityResult.upserts {
            let nameKey = EntityResolver.normalizeName(page.name)
            if !nameKey.isEmpty, newEntityRefs[nameKey] == nil {
                newEntityRefs[nameKey] = page
            }
            for alias in page.aliases where !EntityResolver.isGenericRoleTerm(alias) {
                let aliasKey = EntityResolver.normalizeName(alias)
                if !aliasKey.isEmpty, newEntityRefs[aliasKey] == nil {
                    newEntityRefs[aliasKey] = page
                }
            }
        }
        let shouldResolve = !mergedCatalog.isEmpty || !(idMapping?.isEmpty ?? true)
        var ungroundedFactCount = 0
        var factEvents = DeltaExtractor.parseFactItems(
            dto.facts,
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            entityLookup: lookupIndex,
            idMapping: idMapping,
            newEntityRefs: newEntityRefs,
            shouldResolveEntities: shouldResolve,
            now: now,
            ungroundedCount: &ungroundedFactCount
        )
        let negatedEvents = parseNegatedFactIDs(
            dto.negatedFactIDs,
            nodeID: nodeID,
            existingFactsByEntity: existingFactsByEntity,
            idMapping: idMapping,
            now: now
        )
        factEvents.append(contentsOf: negatedEvents)

        return (
            upserts: entityResult.upserts,
            factEvents: factEvents,
            added: entityResult.added,
            updated: entityResult.updated,
            ungroundedFactCount: ungroundedFactCount
        )
    }

    static func parseEntities(
        from raw: String,
        existingPages: [EntityPage],
        targetKind: EntityKind? = nil,
        idMapping: EntityResolver.ExtractionIDMapping? = nil,
        groundingText: String? = nil,
        now: Date = Date()
    ) throws -> (upserts: [EntityPage], added: Int, updated: Int) {
        let dto = try ExtractionSchema.decode(
            ExtractionSchema.EntityExtractionResponseDTO.self,
            from: raw,
            invalidMessage: "无法解析为设定 JSON 字典"
        )
        guard dto.hasEntitiesKey else {
            throw DeltaParseError.invalidStructure("缺少 entities 数组字段")
        }
        return applyEntityItems(
            dto.entities,
            existingPages: existingPages,
            targetKind: targetKind,
            idMapping: idMapping,
            groundingText: groundingText,
            now: now
        )
    }

    private static func applyEntityItems(
        _ rawItems: [ExtractionSchema.EntityItemDTO],
        existingPages: [EntityPage],
        targetKind: EntityKind?,
        idMapping: EntityResolver.ExtractionIDMapping?,
        groundingText: String?,
        now: Date
    ) -> (upserts: [EntityPage], added: Int, updated: Int) {
        let originalByID = Dictionary(uniqueKeysWithValues: existingPages.map { ($0.id, $0) })
        var lookupIndex = EntityResolver.EntityLookupIndex(pages: existingPages)
        var usedIDs = Set(originalByID.keys)
        var upsertsByID: [String: EntityPage] = [:]
        var orderedUpsertIDs: [String] = []
        var addedIDs = Set<String>()
        var updatedIDs = Set<String>()

        for item in rawItems {
            let name = item.name
            guard !name.isEmpty else { continue }

            let explicitChanged = item.changed
            let resolvedKind = targetKind ?? parseKind(item.kind) ?? .character
            let incomingAliases = EntityResolver.sanitizedAliases(item.aliases, canonicalName: name)
            let incomingTriggerKeywords = item.triggerKeywords.filter {
                EntityResolver.normalizeName($0) != EntityResolver.normalizeName(name)
            }
            let parsedActivation: EntityActivationMode =
                item.activationMode == "always" ? .always : .mentioned

            let resolution = lookupIndex.resolve(
                rawID: item.id,
                name: name,
                aliases: incomingAliases,
                expectedKind: resolvedKind,
                mapping: idMapping
            )

            switch resolution {
            case .matched(let matchedPage):
                var merged = upsertsByID[matchedPage.id] ?? matchedPage
                if merged.isLocked {
                    continue
                }
                // 严禁把不兼容的新真名自动塞进已有实体 aliases；仅采纳显式声明的非泛称 aliases。
                let nextAliases = EntityResolver.sanitizedAliases(
                    merged.aliases + incomingAliases,
                    canonicalName: merged.name
                )
                let nextKeywords = EntityResolver.deduplicatedNonEmptyStrings(
                    merged.triggerKeywords + incomingTriggerKeywords
                )
                if explicitChanged == false
                    && nextAliases == merged.aliases
                    && nextKeywords == merged.triggerKeywords {
                    continue
                }

                merged.aliases = nextAliases
                merged.triggerKeywords = nextKeywords
                if merged.kind == .lore, parsedActivation == .always {
                    merged.activationMode = .always
                }
                if !item.identity.isEmpty {
                    let clean = cleanField(item.identity, maxLength: NarrativeConfig.EntityFieldLimit.identity, referenceTexts: [])
                    if !clean.isEmpty { merged.identity = clean }
                }
                if !item.summary.isEmpty {
                    let clean = cleanField(item.summary, maxLength: NarrativeConfig.EntityFieldLimit.summary, referenceTexts: [merged.identity])
                    if !clean.isEmpty { merged.summary = clean }
                }
                if !item.voiceProfile.isEmpty, merged.kind == .character {
                    let clean = cleanField(
                        item.voiceProfile,
                        maxLength: NarrativeConfig.EntityFieldLimit.voiceProfile,
                        referenceTexts: [merged.identity, merged.summary]
                    )
                    if !clean.isEmpty { merged.voiceProfile = clean }
                }
                if !item.hardBoundaries.isEmpty {
                    merged.hardBoundaries = EntityResolver.deduplicatedNonEmptyStrings(
                        merged.hardBoundaries + item.hardBoundaries
                    )
                }

                if let baseline = originalByID[merged.id] {
                    let contentChanged = merged.aliases != baseline.aliases
                        || merged.triggerKeywords != baseline.triggerKeywords
                        || merged.activationMode != baseline.activationMode
                        || merged.identity != baseline.identity
                        || merged.summary != baseline.summary
                        || merged.voiceProfile != baseline.voiceProfile
                        || merged.hardBoundaries != baseline.hardBoundaries
                    guard contentChanged else { continue }
                    merged.updatedAt = now
                    updatedIDs.insert(merged.id)
                } else {
                    merged.updatedAt = now
                }

                lookupIndex.register(merged)
                if upsertsByID[merged.id] == nil {
                    orderedUpsertIDs.append(merged.id)
                }
                upsertsByID[merged.id] = merged

            case .ambiguous:
                continue

            case .notFound:
                guard !EntityResolver.isGenericRoleTerm(name) else { continue }
                if let cleanGrounding = groundingText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !cleanGrounding.isEmpty,
                   !isEntityMentionedInGrounding(name: name, aliases: incomingAliases, text: cleanGrounding) {
                    continue
                }

                // 新建实体 ID 由本地确定性哈希生成，不使用模型输出的 rawID。
                let candidateID = makeDeterministicEntityID(kind: resolvedKind, name: name, usedIDs: &usedIDs)

                let cleanIdentity = cleanField(item.identity, maxLength: NarrativeConfig.EntityFieldLimit.identity, referenceTexts: [])
                let dedupedSummary = EntityResolver.deduplicateCrossFieldText(
                    primary: item.summary,
                    referenceTexts: [cleanIdentity]
                )
                let cleanSummary = EntityResolver.trimToSentenceBoundary(
                    dedupedSummary.isEmpty ? item.summary : dedupedSummary,
                    maxLength: NarrativeConfig.EntityFieldLimit.summary
                )
                let cleanVoice = resolvedKind == .character
                    ? cleanField(item.voiceProfile, maxLength: NarrativeConfig.EntityFieldLimit.voiceProfile, referenceTexts: [cleanIdentity, cleanSummary])
                    : ""

                let created = EntityPage(
                    id: candidateID,
                    kind: resolvedKind,
                    name: name,
                    aliases: incomingAliases,
                    triggerKeywords: EntityResolver.deduplicatedNonEmptyStrings(incomingTriggerKeywords),
                    activationMode: resolvedKind == .lore ? parsedActivation : .mentioned,
                    summary: cleanSummary,
                    identity: cleanIdentity,
                    voiceProfile: cleanVoice,
                    hardBoundaries: EntityResolver.deduplicatedNonEmptyStrings(item.hardBoundaries),
                    updatedAt: now
                )
                lookupIndex.register(created)
                orderedUpsertIDs.append(candidateID)
                upsertsByID[candidateID] = created
                addedIDs.insert(candidateID)
            }
        }
        let upserts = orderedUpsertIDs.compactMap { upsertsByID[$0] }
        return (upserts, addedIDs.count, updatedIDs.count)
    }

    /// 统一生成新建实体的确定性持久化 ID，全管线共用同一格式。
    static func makeDeterministicEntityID(
        kind: EntityKind,
        name: String,
        usedIDs: inout Set<String>
    ) -> String {
        var slugIndex = 0
        var candidateID = ""
        repeat {
            let seed = slugIndex == 0
                ? "\(kind.rawValue):\(name)"
                : "\(kind.rawValue):\(name):\(slugIndex)"
            candidateID = "\(kind.rawValue)_\(ContentHash.of(seed).prefix(12))"
            slugIndex += 1
        } while !usedIDs.insert(candidateID).inserted
        return candidateID
    }

    // MARK: - 终态实体整理 Pass（仅清理档案与近况，不修改剧情线）

    /// 筛选全书同步后需要执行终态整理的实体：多轮反复修改、活跃近况膨胀、摘要过长或存在跨字段重复。
    static func entitiesNeedingConsolidation(
        pages: [EntityPage],
        factsByEntity: [String: [WorldFactEvent]],
        touchCounts: [String: Int],
        limit: Int = NarrativeConfig.EntityPromptQuota.consolidationEntities
    ) -> [EntityPage] {
        guard !pages.isEmpty, limit > 0 else { return [] }
        return pages
            .filter { page in
                guard !page.isLocked else { return false }
                let touches = touchCounts[page.id, default: 0]
                let factCount = factsByEntity[page.id]?.count ?? 0
                return touches >= NarrativeConfig.Consolidation.minTouchCount
                    || factCount >= NarrativeConfig.Consolidation.minFactCount
                    || page.summary.count > NarrativeConfig.Consolidation.summaryTriggerLength
                    || EntityResolver.hasDuplicateSentencesAcrossFields(in: page)
            }
            .sorted { lhs, rhs in
                let lhsScore = touchCounts[lhs.id, default: 0] * 2 + (factsByEntity[lhs.id]?.count ?? 0)
                let rhsScore = touchCounts[rhs.id, default: 0] * 2 + (factsByEntity[rhs.id]?.count ?? 0)
                if lhsScore != rhsScore { return lhsScore > rhsScore }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id < rhs.id
            }
            .prefix(limit)
            .map { $0 }
    }

    static func buildConsolidationPayload(
        pages: [EntityPage],
        factsByEntity: [String: [WorldFactEvent]]
    ) -> (messages: [LLMMessage], mapping: EntityResolver.ExtractionIDMapping) {
        let relevantFacts = collectRelevantFacts(
            for: pages,
            existingFactsByEntity: factsByEntity,
            perEntityLimit: 16
        )
        let mapping = EntityResolver.ExtractionIDMapping.build(
            entities: pages,
            facts: relevantFacts
        )

        let systemPrompt = """
        【任务】
        对本轮同步后的实体档案与活跃近况执行去重、精简与失效清理。

        【输出格式】
        仅返回严格 JSON 对象（不输出解释文字或额外键名）：
        {"entities":[{"id":"","changed":true,"identity":"","summary":"","voice_profile":"","hard_boundaries":[""]}],"negated_fact_ids":[""]}

        【硬性约束】
        1. 严禁虚构正文中不存在的新设定；必须使用下方给定的短编号（如 `"E1"`、`"F1"`）。
        2. 消除 `identity`、`summary`、`voice_profile` 之间的重复表达与同义复述，修整断句残片；若某实体已足够干净，设 `"changed": false` 或省略。
        3. `character.summary` 仅保留稳定性格、价值观与长期背景，剔除过时的位置、短期目标或瞬时动作；无需改动的字段留空 `""` 即可保留原值。
        4. 核查每个实体下方的「当前近况」（`F1/F2…`）：将已被后续剧情推翻、早已完成、彼此矛盾或误记为近况的瞬时动作编号填入 `negated_fact_ids`（如 `["F1","F3"]`）。
        5. 仅整理档案与近况，不得生成或改动任何剧情线事件。
        """

        var userLines = ["【待整理实体与当前近况（引用请填短编号 E1/F1…）】"]
        for page in pages {
            userLines.append(
                contentsOf: formatExistingPagePromptLines(
                    page: page,
                    facts: factsByEntity[page.id] ?? [],
                    mapping: mapping,
                    factLimit: 16
                )
            )
        }

        return (
            messages: [
                .system(systemPrompt),
                .user(userLines.joined(separator: "\n")),
            ],
            mapping: mapping
        )
    }

    static func parseConsolidationResult(
        from raw: String,
        targetPages: [EntityPage],
        factsByEntity: [String: [WorldFactEvent]],
        idMapping: EntityResolver.ExtractionIDMapping,
        nodeID: String,
        now: Date = Date()
    ) throws -> PlotNodeDelta {
        let dto = try ExtractionSchema.decode(
            ExtractionSchema.EntityExtractionResponseDTO.self,
            from: raw,
            invalidMessage: "无法解析为整理结果 JSON 字典"
        )

        let targetByID = Dictionary(uniqueKeysWithValues: targetPages.map { ($0.id, $0) })
        var replacements: [EntityPage] = []

        for item in dto.entities {
            if item.changed == false {
                continue
            }
            let shortToken = EntityResolver.parseShortIDToken(item.id, prefix: "E")
            guard let resolvedID = shortToken.flatMap({ idMapping.entityShortToReal[$0] })
                    ?? (targetByID[item.id] != nil ? item.id : nil),
                  let baseline = targetByID[resolvedID],
                  !baseline.isLocked else {
                continue
            }

            var updated = baseline
            let candidateIdentity = item.identity.isEmpty ? baseline.identity : item.identity
            updated.identity = cleanField(
                candidateIdentity,
                maxLength: NarrativeConfig.EntityFieldLimit.identity,
                referenceTexts: []
            )
            let candidateSummary = item.summary.isEmpty ? baseline.summary : item.summary
            updated.summary = cleanField(
                candidateSummary,
                maxLength: NarrativeConfig.EntityFieldLimit.summary,
                referenceTexts: [updated.identity]
            )

            if updated.kind == .character {
                let candidateVoice = item.voiceProfile.isEmpty ? baseline.voiceProfile : item.voiceProfile
                updated.voiceProfile = cleanField(
                    candidateVoice,
                    maxLength: NarrativeConfig.EntityFieldLimit.voiceProfile,
                    referenceTexts: [updated.identity, updated.summary]
                )
            } else {
                updated.voiceProfile = ""
            }

            if !item.hardBoundaries.isEmpty {
                updated.hardBoundaries = EntityResolver.deduplicatedNonEmptyStrings(item.hardBoundaries)
            }

            let changed = updated.identity != baseline.identity
                || updated.summary != baseline.summary
                || updated.voiceProfile != baseline.voiceProfile
                || updated.hardBoundaries != baseline.hardBoundaries
            if changed {
                updated.updatedAt = now
                replacements.append(updated)
            }
        }

        let retractedFacts = parseNegatedFactIDs(
            dto.negatedFactIDs,
            nodeID: nodeID,
            existingFactsByEntity: factsByEntity,
            idMapping: idMapping,
            now: now
        )

        return PlotNodeDelta(
            entityPageReplacements: replacements,
            factEvents: retractedFacts
        )
    }

    static func parseNegatedFactIDs(
        _ rawNegated: [String],
        nodeID: String,
        existingFactsByEntity: [String: [WorldFactEvent]],
        idMapping: EntityResolver.ExtractionIDMapping?,
        now: Date = Date()
    ) -> [WorldFactEvent] {
        guard !rawNegated.isEmpty else { return [] }

        var factByID: [String: WorldFactEvent] = [:]
        for facts in existingFactsByEntity.values {
            for fact in facts where !fact.id.isEmpty {
                factByID[fact.id] = fact
            }
        }
        guard !factByID.isEmpty else { return [] }

        var seenIDs = Set<String>()
        var events: [WorldFactEvent] = []
        for (idx, token) in rawNegated.enumerated() {
            let shortToken = EntityResolver.parseShortIDToken(token, prefix: "F")
            let resolvedID: String
            if let shortToken, let mapped = idMapping?.factShortToReal[shortToken] {
                resolvedID = mapped
            } else if idMapping == nil || (idMapping?.factShortToReal.isEmpty ?? true) {
                resolvedID = token
            } else {
                // 请求已下发短编号表时，拒绝模型凭空编造的未映射 ID。
                continue
            }
            guard seenIDs.insert(resolvedID).inserted,
                  let target = factByID[resolvedID] else {
                continue
            }
            events.append(
                WorldFactEvent(
                    id: "\(nodeID)_retract_\(idx)_\(ContentHash.of(target.id).prefix(8))",
                    entityID: target.entityID,
                    attribute: target.attribute,
                    value: target.value,
                    nodeID: nodeID,
                    authority: .canonProseQuote,
                    supersedesEventID: target.id,
                    quoteAnchor: nil,
                    isRetracted: true,
                    createdAt: now
                )
            )
        }
        return events
    }

    static func collectRelevantFacts(
        for pages: [EntityPage],
        existingFactsByEntity: [String: [WorldFactEvent]],
        perEntityLimit: Int
    ) -> [WorldFactEvent] {
        guard perEntityLimit > 0 else { return [] }
        var out: [WorldFactEvent] = []
        for page in pages {
            let facts = (existingFactsByEntity[page.id] ?? [])
                .filter { !$0.isRetracted }
                .sorted { lhs, rhs in
                    if lhs.attribute != rhs.attribute { return lhs.attribute < rhs.attribute }
                    return lhs.id < rhs.id
                }
                .prefix(perEntityLimit)
            out.append(contentsOf: facts)
        }
        return out
    }

    private static func formatExistingPagePromptLines(
        page: EntityPage,
        facts: [WorldFactEvent],
        mapping: EntityResolver.ExtractionIDMapping,
        factLimit: Int = 8
    ) -> [String] {
        let shortID = mapping.entityRealToShort[page.id] ?? page.id
        let aliasText = page.aliases.isEmpty ? "" : "（别名：\(page.aliases.joined(separator: "、"))）"
        var lines = ["- \(shortID) | [\(page.kind.rawValue)] \(page.name)\(aliasText)"]
        let cleanIdentity = page.identity.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanIdentity.isEmpty {
            lines.append("  \(page.kind.identityLabel)：\(cleanIdentity)")
        }
        let cleanSummary = page.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSummary.isEmpty {
            lines.append("  \(page.kind.summaryLabel)：\(cleanSummary)")
        }
        if page.kind == .character {
            let cleanVoice = page.voiceProfile.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanVoice.isEmpty {
                lines.append("  说话风格：\(cleanVoice)")
            }
        }
        if !page.hardBoundaries.isEmpty {
            lines.append("  \(page.kind.boundariesLabel)：\(page.hardBoundaries.joined(separator: "；"))")
        }
        let activeFacts = facts
            .filter { !$0.isRetracted }
            .sorted { lhs, rhs in
                if lhs.attribute != rhs.attribute { return lhs.attribute < rhs.attribute }
                return lhs.id < rhs.id
            }
        if !activeFacts.isEmpty {
            let factTokens = activeFacts.prefix(max(0, factLimit)).map { fact in
                let fShort = mapping.factRealToShort[fact.id] ?? fact.id
                return "\(fShort)[\(fact.attribute)]=\(fact.value)"
            }
            lines.append("  当前近况：" + factTokens.joined(separator: "；"))
        }
        return lines
    }

    private static func cleanField(
        _ text: String,
        maxLength: Int,
        referenceTexts: [String]
    ) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let deduped = EntityResolver.deduplicateCrossFieldText(
            primary: trimmed,
            referenceTexts: referenceTexts
        )
        return EntityResolver.trimToSentenceBoundary(deduped, maxLength: maxLength)
    }

    private static func isEntityMentionedInGrounding(
        name: String,
        aliases: [String],
        text: String
    ) -> Bool {
        let candidates = ([name] + aliases)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !EntityResolver.isGenericRoleTerm($0) }
        guard !candidates.isEmpty else { return false }
        let normalizedText = EntityResolver.normalizeName(text)
        return candidates.contains { candidate in
            if text.localizedCaseInsensitiveContains(candidate) {
                return true
            }
            let normCandidate = EntityResolver.normalizeName(candidate)
            return normCandidate.count >= 2 && normalizedText.contains(normCandidate)
        }
    }

    static func parseKind(_ raw: String) -> EntityKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "character", "人物":
            return .character
        case "location", "地点":
            return .location
        case "artifact", "物件":
            return .artifact
        case "lore", "世界观":
            return .lore
        default:
            return nil
        }
    }

    static func parseStringArray(_ value: Any?) -> [String] {
        if let strings = value as? [String] {
            return EntityResolver.deduplicatedNonEmptyStrings(strings)
        }
        if let raw = value as? String {
            let parts = raw
                .replacingOccurrences(of: "，", with: "\n")
                .replacingOccurrences(of: "、", with: "\n")
                .replacingOccurrences(of: ",", with: "\n")
                .split(whereSeparator: \.isNewline)
                .map(String.init)
            return EntityResolver.deduplicatedNonEmptyStrings(parts)
        }
        return []
    }
}
