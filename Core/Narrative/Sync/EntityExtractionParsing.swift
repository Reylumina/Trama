import Foundation

extension EntityExtractor {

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
        let parsingContext = DeltaExtractor.DeltaParsingContext(
            excerpt: excerpt,
            nodeID: nodeID,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset,
            entityLookup: lookupIndex,
            idMapping: idMapping,
            newEntityRefs: newEntityRefs,
            shouldResolveEntities: shouldResolve,
            now: now
        )
        var factEvents = DeltaExtractor.parseFactItems(
            dto.facts,
            context: parsingContext,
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

    private struct ParsedEntityItem {
        let item: ExtractionSchema.EntityItemDTO
        let name: String
        let kind: EntityKind
        let incomingAliases: [String]
        let incomingTriggerKeywords: [String]
        let activationMode: EntityActivationMode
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
            let parsed = ParsedEntityItem(
                item: item,
                name: name,
                kind: targetKind ?? parseKind(item.kind) ?? .character,
                incomingAliases: EntityResolver.sanitizedAliases(item.aliases, canonicalName: name),
                incomingTriggerKeywords: item.triggerKeywords.filter {
                    EntityResolver.normalizeName($0) != EntityResolver.normalizeName(name)
                },
                activationMode: item.activationMode == "always" ? .always : .mentioned
            )

            let resolution = lookupIndex.resolve(
                rawID: item.id,
                name: name,
                aliases: parsed.incomingAliases,
                expectedKind: parsed.kind,
                mapping: idMapping
            )

            switch resolution {
            case .matched(let matchedPage):
                guard let merged = mergeMatchedEntityItem(
                    parsed,
                    matchedPage: upsertsByID[matchedPage.id] ?? matchedPage,
                    baseline: originalByID[matchedPage.id],
                    now: now,
                    updatedIDs: &updatedIDs
                ) else { continue }
                lookupIndex.register(merged)
                if upsertsByID[merged.id] == nil {
                    orderedUpsertIDs.append(merged.id)
                }
                upsertsByID[merged.id] = merged

            case .ambiguous:
                continue

            case .notFound:
                guard let created = createNewEntityItem(
                    parsed,
                    groundingText: groundingText,
                    usedIDs: &usedIDs,
                    now: now
                ) else { continue }
                lookupIndex.register(created)
                orderedUpsertIDs.append(created.id)
                upsertsByID[created.id] = created
                addedIDs.insert(created.id)
            }
        }
        return (orderedUpsertIDs.compactMap { upsertsByID[$0] }, addedIDs.count, updatedIDs.count)
    }

    private static func mergeMatchedEntityItem(
        _ parsed: ParsedEntityItem,
        matchedPage: EntityPage,
        baseline: EntityPage?,
        now: Date,
        updatedIDs: inout Set<String>
    ) -> EntityPage? {
        var merged = matchedPage
        guard !merged.isLocked else { return nil }

        // 严禁把不兼容的新真名自动塞进已有实体 aliases；仅采纳显式声明的非泛称 aliases。
        let nextAliases = EntityResolver.sanitizedAliases(
            merged.aliases + parsed.incomingAliases,
            canonicalName: merged.name
        )
        let nextKeywords = EntityResolver.deduplicatedNonEmptyStrings(
            merged.triggerKeywords + parsed.incomingTriggerKeywords
        )
        if parsed.item.changed == false
            && nextAliases == merged.aliases
            && nextKeywords == merged.triggerKeywords {
            return nil
        }

        merged.aliases = nextAliases
        merged.triggerKeywords = nextKeywords
        if merged.kind == .lore, parsed.activationMode == .always {
            merged.activationMode = .always
        }
        applyFieldUpdate(&merged.identity, incoming: parsed.item.identity, maxLength: NarrativeConfig.EntityFieldLimit.identity, referenceTexts: [])
        applyFieldUpdate(&merged.summary, incoming: parsed.item.summary, maxLength: NarrativeConfig.EntityFieldLimit.summary, referenceTexts: [merged.identity])
        if merged.kind == .character {
            applyFieldUpdate(&merged.voiceProfile, incoming: parsed.item.voiceProfile, maxLength: NarrativeConfig.EntityFieldLimit.voiceProfile, referenceTexts: [merged.identity, merged.summary])
        }
        if !parsed.item.hardBoundaries.isEmpty {
            merged.hardBoundaries = EntityResolver.deduplicatedNonEmptyStrings(
                merged.hardBoundaries + parsed.item.hardBoundaries
            )
        }

        if let baseline {
            let contentChanged = merged.aliases != baseline.aliases
                || merged.triggerKeywords != baseline.triggerKeywords
                || merged.activationMode != baseline.activationMode
                || merged.identity != baseline.identity
                || merged.summary != baseline.summary
                || merged.voiceProfile != baseline.voiceProfile
                || merged.hardBoundaries != baseline.hardBoundaries
            guard contentChanged else { return nil }
            updatedIDs.insert(merged.id)
        }
        merged.updatedAt = now
        return merged
    }

    private static func applyFieldUpdate(
        _ target: inout String,
        incoming: String,
        maxLength: Int,
        referenceTexts: [String]
    ) {
        guard !incoming.isEmpty else { return }
        let clean = cleanField(incoming, maxLength: maxLength, referenceTexts: referenceTexts)
        if !clean.isEmpty { target = clean }
    }

    private static func createNewEntityItem(
        _ parsed: ParsedEntityItem,
        groundingText: String?,
        usedIDs: inout Set<String>,
        now: Date
    ) -> EntityPage? {
        guard !EntityResolver.isGenericRoleTerm(parsed.name) else { return nil }
        if let cleanGrounding = groundingText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cleanGrounding.isEmpty,
           !isEntityMentionedInGrounding(name: parsed.name, aliases: parsed.incomingAliases, text: cleanGrounding) {
            return nil
        }

        // 新建实体 ID 由本地确定性哈希生成，不使用模型输出的 rawID。
        let candidateID = makeDeterministicEntityID(kind: parsed.kind, name: parsed.name, usedIDs: &usedIDs)
        let cleanIdentity = cleanField(parsed.item.identity, maxLength: NarrativeConfig.EntityFieldLimit.identity, referenceTexts: [])
        let dedupedSummary = EntityResolver.deduplicateCrossFieldText(
            primary: parsed.item.summary,
            referenceTexts: [cleanIdentity]
        )
        let cleanSummary = EntityResolver.trimToSentenceBoundary(
            dedupedSummary.isEmpty ? parsed.item.summary : dedupedSummary,
            maxLength: NarrativeConfig.EntityFieldLimit.summary
        )
        let cleanVoice = parsed.kind == .character
            ? cleanField(parsed.item.voiceProfile, maxLength: NarrativeConfig.EntityFieldLimit.voiceProfile, referenceTexts: [cleanIdentity, cleanSummary])
            : ""

        return EntityPage(
            id: candidateID,
            kind: parsed.kind,
            name: parsed.name,
            aliases: parsed.incomingAliases,
            triggerKeywords: EntityResolver.deduplicatedNonEmptyStrings(parsed.incomingTriggerKeywords),
            activationMode: parsed.kind == .lore ? parsed.activationMode : .mentioned,
            summary: cleanSummary,
            identity: cleanIdentity,
            voiceProfile: cleanVoice,
            hardBoundaries: EntityResolver.deduplicatedNonEmptyStrings(parsed.item.hardBoundaries),
            updatedAt: now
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
