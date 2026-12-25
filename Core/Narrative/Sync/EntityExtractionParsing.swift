import Foundation

extension EntityExtractor {

    @MainActor
    static func refreshEntities(
        from text: String,
        session: ProjectSession,
        store: AppStore,
        targetKind: EntityKind? = nil
    ) async throws -> (added: Int, updated: Int) {
        let context = try WorldRequestContext.makeForNarrativeSync(store: store)
        return try await NarrativeSyncGate.shared.withLock(projectID: session.project.id) {
            let snapshot = session.ensureNarrativeState().extractionSnapshot()
            let excerpt = PromptComposer.codePointTail(text, limit: 6_000)
            let extractionPayload = buildExtractionPayload(
                manuscriptTail: excerpt,
                existingPages: snapshot.knownEntities,
                existingFactsByEntity: snapshot.factsByEntity,
                targetKind: targetKind
            )
            let raw = try await context.completeStructured(extractionPayload.messages)
            try Task.checkCancellation()

            let latestPages = Array(
                session.ensureNarrativeState()
                    .currentState()
                    .entityPages
                    .values
            )
            let parsed = try parseEntities(
                from: raw,
                existingPages: latestPages,
                targetKind: targetKind,
                idMapping: extractionPayload.mapping,
                groundingText: excerpt
            )
            if !parsed.upserts.isEmpty {
                _ = try session.commitNarrativeDelta(
                    PlotNodeDelta(entityPageUpserts: parsed.upserts),
                    summary: "更新档案"
                )
            }
            return (parsed.added, parsed.updated)
        }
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

    private struct EntityUpsertInput {
        let rawID: String
        let name: String
        let kind: EntityKind
        let aliases: [String]
        let triggerKeywords: [String]
        let activationMode: EntityActivationMode
        let identity: String
        let summary: String
        let voiceProfile: String
        let hardBoundaries: [String]
        let changed: Bool?
        let quote: String
    }

    private enum EntityUpsertMode {
        case full(groundingText: String?)
        case plot(excerpt: String, pageIndex: Int, baseUTF16Offset: Int)

        var isPlot: Bool {
            if case .plot = self { return true }
            return false
        }
    }

    private struct EntityUpsertBatchResult {
        let upserts: [EntityPage]
        let addedCount: Int
        let updatedCount: Int
        let droppedCount: Int
        let newEntityRefs: [String: EntityPage]
    }

    private struct EntityUpsertAccumulator {
        let originalByID: [String: EntityPage]
        var lookupIndex: EntityResolver.EntityLookupIndex
        var usedIDs: Set<String>
        var upsertsByID: [String: EntityPage] = [:]
        var orderedUpsertIDs: [String] = []
        var addedIDs: Set<String> = []
        var updatedIDs: Set<String> = []
        var newEntityRefs: [String: EntityPage] = [:]
        var droppedCount = 0

        init(existingPages: [EntityPage]) {
            originalByID = Dictionary(uniqueKeysWithValues: existingPages.map { ($0.id, $0) })
            lookupIndex = EntityResolver.EntityLookupIndex(pages: existingPages)
            usedIDs = Set(originalByID.keys)
        }

        mutating func storeUpsert(_ page: EntityPage, added: Bool) {
            lookupIndex.register(page)
            if upsertsByID[page.id] == nil {
                orderedUpsertIDs.append(page.id)
            }
            upsertsByID[page.id] = page
            if added {
                addedIDs.insert(page.id)
            }
        }

        func result() -> EntityUpsertBatchResult {
            EntityUpsertBatchResult(
                upserts: orderedUpsertIDs.compactMap { upsertsByID[$0] },
                addedCount: addedIDs.count,
                updatedCount: updatedIDs.count,
                droppedCount: droppedCount,
                newEntityRefs: newEntityRefs
            )
        }
    }

    private static func applyEntityItems(
        _ rawItems: [ExtractionSchema.EntityItemDTO],
        existingPages: [EntityPage],
        targetKind: EntityKind?,
        idMapping: EntityResolver.ExtractionIDMapping?,
        groundingText: String?,
        now: Date
    ) -> (upserts: [EntityPage], added: Int, updated: Int) {
        let inputs = makeEntityInputs(rawItems, targetKind: targetKind)
        let result = upsertEntityBatch(
            inputs,
            existingPages: existingPages,
            idMapping: idMapping,
            now: now,
            mode: .full(groundingText: groundingText)
        )
        return (result.upserts, result.addedCount, result.updatedCount)
    }

    static func upsertNewEntitiesForPlot(
        _ rawItems: [ExtractionSchema.EntityItemDTO],
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        knownEntities: [EntityPage],
        idMapping: EntityResolver.ExtractionIDMapping?,
        now: Date
    ) -> (upserts: [EntityPage], newEntityRefs: [String: EntityPage], droppedCount: Int) {
        let inputs = makeEntityInputs(rawItems, targetKind: nil)
        let result = upsertEntityBatch(
            inputs,
            existingPages: knownEntities,
            idMapping: idMapping,
            now: now,
            mode: .plot(
                excerpt: excerpt,
                pageIndex: pageIndex,
                baseUTF16Offset: baseUTF16Offset
            )
        )
        return (result.upserts, result.newEntityRefs, result.droppedCount)
    }

    private static func makeEntityInputs(
        _ rawItems: [ExtractionSchema.EntityItemDTO],
        targetKind: EntityKind?
    ) -> [EntityUpsertInput] {
        rawItems.map { item in
            let name = item.name
            return EntityUpsertInput(
                rawID: item.id,
                name: name,
                kind: targetKind ?? parseKind(item.kind) ?? .character,
                aliases: EntityResolver.sanitizedAliases(item.aliases, canonicalName: name),
                triggerKeywords: item.triggerKeywords.filter {
                    EntityResolver.normalizeName($0) != EntityResolver.normalizeName(name)
                },
                activationMode: item.activationMode == "always" ? .always : .mentioned,
                identity: item.identity,
                summary: item.summary,
                voiceProfile: item.voiceProfile,
                hardBoundaries: item.hardBoundaries,
                changed: item.changed,
                quote: item.quote
            )
        }
    }

    private static func upsertEntityBatch(
        _ inputs: [EntityUpsertInput],
        existingPages: [EntityPage],
        idMapping: EntityResolver.ExtractionIDMapping?,
        now: Date,
        mode: EntityUpsertMode
    ) -> EntityUpsertBatchResult {
        var state = EntityUpsertAccumulator(existingPages: existingPages)
        for input in inputs {
            applyEntityUpsert(
                input,
                mode: mode,
                idMapping: idMapping,
                now: now,
                state: &state
            )
        }
        return state.result()
    }

    private static func applyEntityUpsert(
        _ input: EntityUpsertInput,
        mode: EntityUpsertMode,
        idMapping: EntityResolver.ExtractionIDMapping?,
        now: Date,
        state: inout EntityUpsertAccumulator
    ) {
        guard !input.name.isEmpty else { return }
        if mode.isPlot, EntityResolver.isGenericRoleTerm(input.name) {
            state.droppedCount += 1
            return
        }

        let resolution = state.lookupIndex.resolve(
            rawID: input.rawID,
            name: input.name,
            aliases: input.aliases,
            expectedKind: input.kind,
            mapping: idMapping,
            newEntityRefs: state.newEntityRefs
        )
        switch resolution {
        case .matched(let matchedPage):
            handleMatchedEntity(
                input,
                matchedPage: matchedPage,
                mode: mode,
                now: now,
                state: &state
            )
        case .ambiguous:
            if mode.isPlot {
                state.droppedCount += 1
            }
        case .notFound:
            handleMissingEntity(
                input,
                mode: mode,
                now: now,
                state: &state
            )
        }
    }

    private static func handleMatchedEntity(
        _ input: EntityUpsertInput,
        matchedPage: EntityPage,
        mode: EntityUpsertMode,
        now: Date,
        state: inout EntityUpsertAccumulator
    ) {
        let current = state.upsertsByID[matchedPage.id] ?? matchedPage
        if current.isLocked {
            if mode.isPlot {
                registerNewEntityRef(
                    name: input.name,
                    aliases: input.aliases,
                    page: current,
                    into: &state.newEntityRefs
                )
            }
            return
        }

        switch mode {
        case .full:
            mergeFullEntity(input, current: current, now: now, state: &state)
        case .plot:
            mergePlotEntity(input, current: current, now: now, state: &state)
        }
    }

    private static func mergeFullEntity(
        _ input: EntityUpsertInput,
        current: EntityPage,
        now: Date,
        state: inout EntityUpsertAccumulator
    ) {
        var merged = current
        let nextAliases = EntityResolver.sanitizedAliases(
            merged.aliases + input.aliases,
            canonicalName: merged.name
        )
        let nextKeywords = EntityResolver.deduplicatedNonEmptyStrings(
            merged.triggerKeywords + input.triggerKeywords
        )
        if input.changed == false,
           nextAliases == merged.aliases,
           nextKeywords == merged.triggerKeywords {
            return
        }

        merged.aliases = nextAliases
        merged.triggerKeywords = nextKeywords
        if merged.kind == .lore, input.activationMode == .always {
            merged.activationMode = .always
        }
        applyFieldUpdate(
            &merged.identity,
            incoming: input.identity,
            maxLength: NarrativeConfig.EntityFieldLimit.identity,
            referenceTexts: []
        )
        applyFieldUpdate(
            &merged.summary,
            incoming: input.summary,
            maxLength: NarrativeConfig.EntityFieldLimit.summary,
            referenceTexts: [merged.identity]
        )
        if merged.kind == .character {
            applyFieldUpdate(
                &merged.voiceProfile,
                incoming: input.voiceProfile,
                maxLength: NarrativeConfig.EntityFieldLimit.voiceProfile,
                referenceTexts: [merged.identity, merged.summary]
            )
        }
        if !input.hardBoundaries.isEmpty {
            merged.hardBoundaries = EntityResolver.deduplicatedNonEmptyStrings(
                merged.hardBoundaries + input.hardBoundaries
            )
        }

        if let baseline = state.originalByID[merged.id] {
            let contentChanged = merged.aliases != baseline.aliases
                || merged.triggerKeywords != baseline.triggerKeywords
                || merged.activationMode != baseline.activationMode
                || merged.identity != baseline.identity
                || merged.summary != baseline.summary
                || merged.voiceProfile != baseline.voiceProfile
                || merged.hardBoundaries != baseline.hardBoundaries
            guard contentChanged else { return }
            state.updatedIDs.insert(merged.id)
        }
        merged.updatedAt = now
        state.storeUpsert(merged, added: false)
    }

    private static func mergePlotEntity(
        _ input: EntityUpsertInput,
        current: EntityPage,
        now: Date,
        state: inout EntityUpsertAccumulator
    ) {
        var merged = current
        let nextAliases = EntityResolver.sanitizedAliases(
            merged.aliases + input.aliases,
            canonicalName: merged.name
        )
        let nextKeywords = EntityResolver.deduplicatedNonEmptyStrings(
            merged.triggerKeywords + input.triggerKeywords
        )
        let incomingIdentity = input.identity.isEmpty ? input.summary : input.identity
        let mergedIdentity = merged.identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? EntityResolver.trimToSentenceBoundary(
                incomingIdentity,
                maxLength: NarrativeConfig.EntityFieldLimit.identity
            )
            : merged.identity
        let changed = nextAliases != merged.aliases
            || nextKeywords != merged.triggerKeywords
            || mergedIdentity != merged.identity
        if changed {
            merged.aliases = nextAliases
            merged.triggerKeywords = nextKeywords
            merged.identity = mergedIdentity
            merged.updatedAt = now
            state.storeUpsert(merged, added: false)
        }
        registerNewEntityRef(
            name: input.name,
            aliases: input.aliases,
            page: merged,
            into: &state.newEntityRefs
        )
    }

    private static func handleMissingEntity(
        _ input: EntityUpsertInput,
        mode: EntityUpsertMode,
        now: Date,
        state: inout EntityUpsertAccumulator
    ) {
        guard let created = createEntity(input, mode: mode, now: now, state: &state) else {
            return
        }
        state.storeUpsert(created, added: true)
        if mode.isPlot {
            registerNewEntityRef(
                name: input.name,
                aliases: input.aliases,
                page: created,
                into: &state.newEntityRefs
            )
        }
    }

    private static func createEntity(
        _ input: EntityUpsertInput,
        mode: EntityUpsertMode,
        now: Date,
        state: inout EntityUpsertAccumulator
    ) -> EntityPage? {
        switch mode {
        case .full(let groundingText):
            return createFullEntity(input, groundingText: groundingText, now: now, state: &state)
        case .plot(let excerpt, let pageIndex, let baseUTF16Offset):
            return createPlotEntity(
                input,
                excerpt: excerpt,
                pageIndex: pageIndex,
                baseUTF16Offset: baseUTF16Offset,
                now: now,
                state: &state
            )
        }
    }

    private static func createFullEntity(
        _ input: EntityUpsertInput,
        groundingText: String?,
        now: Date,
        state: inout EntityUpsertAccumulator
    ) -> EntityPage? {
        guard !EntityResolver.isGenericRoleTerm(input.name) else { return nil }
        if let cleanGrounding = groundingText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cleanGrounding.isEmpty,
           !isEntityMentionedInGrounding(
               name: input.name,
               aliases: input.aliases,
               text: cleanGrounding
           ) {
            return nil
        }

        let candidateID = makeDeterministicEntityID(
            kind: input.kind,
            name: input.name,
            usedIDs: &state.usedIDs
        )
        let cleanIdentity = cleanField(
            input.identity,
            maxLength: NarrativeConfig.EntityFieldLimit.identity,
            referenceTexts: []
        )
        let dedupedSummary = EntityResolver.deduplicateCrossFieldText(
            primary: input.summary,
            referenceTexts: [cleanIdentity]
        )
        let cleanSummary = EntityResolver.trimToSentenceBoundary(
            dedupedSummary.isEmpty ? input.summary : dedupedSummary,
            maxLength: NarrativeConfig.EntityFieldLimit.summary
        )
        let cleanVoice = input.kind == .character
            ? cleanField(
                input.voiceProfile,
                maxLength: NarrativeConfig.EntityFieldLimit.voiceProfile,
                referenceTexts: [cleanIdentity, cleanSummary]
            )
            : ""

        return EntityPage(
            id: candidateID,
            kind: input.kind,
            name: input.name,
            aliases: input.aliases,
            triggerKeywords: EntityResolver.deduplicatedNonEmptyStrings(input.triggerKeywords),
            activationMode: input.kind == .lore ? input.activationMode : .mentioned,
            summary: cleanSummary,
            identity: cleanIdentity,
            voiceProfile: cleanVoice,
            hardBoundaries: EntityResolver.deduplicatedNonEmptyStrings(input.hardBoundaries),
            updatedAt: now
        )
    }

    private static func createPlotEntity(
        _ input: EntityUpsertInput,
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        now: Date,
        state: inout EntityUpsertAccumulator
    ) -> EntityPage? {
        let groundedByName = !excerpt.isEmpty
            && excerpt.localizedCaseInsensitiveContains(input.name)
        let groundedByQuote = DeltaExtractor.verifiedAnchor(
            quote: input.quote,
            in: excerpt,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset
        ) != nil
        guard groundedByName || groundedByQuote else { return nil }

        let entityID = makeDeterministicEntityID(
            kind: input.kind,
            name: input.name,
            usedIDs: &state.usedIDs
        )
        let incomingIdentity = input.identity.isEmpty ? input.summary : input.identity
        return EntityPage(
            id: entityID,
            kind: input.kind,
            name: input.name,
            aliases: input.aliases,
            triggerKeywords: input.triggerKeywords,
            identity: EntityResolver.trimToSentenceBoundary(
                incomingIdentity,
                maxLength: NarrativeConfig.EntityFieldLimit.identity
            ),
            enabled: true,
            updatedAt: now
        )
    }

    private static func registerNewEntityRef(
        name: String,
        aliases: [String],
        page: EntityPage,
        into refs: inout [String: EntityPage]
    ) {
        let nameKey = EntityResolver.normalizeName(name)
        if !nameKey.isEmpty, refs[nameKey] == nil {
            refs[nameKey] = page
        }
        let pageNameKey = EntityResolver.normalizeName(page.name)
        if !pageNameKey.isEmpty, refs[pageNameKey] == nil {
            refs[pageNameKey] = page
        }
        for alias in aliases where !EntityResolver.isGenericRoleTerm(alias) {
            let key = EntityResolver.normalizeName(alias)
            if !key.isEmpty, refs[key] == nil {
                refs[key] = page
            }
        }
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
            guard let resolvedID = shortToken.flatMap({ idMapping.entities.realID(for: $0) })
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
        var factByID: [String: WorldFactEvent] = [:]
        for facts in existingFactsByEntity.values {
            for fact in facts where !fact.id.isEmpty {
                factByID[fact.id] = fact
            }
        }
        let targets = DeltaExtractor.resolveNegatedTargets(
            rawNegated,
            prefix: "F",
            mapping: idMapping?.facts,
            existingByID: factByID,
            id: \.id
        )
        return targets.map { entry in
            let target = entry.target
            return WorldFactEvent(
                id: "\(nodeID)_retract_\(entry.index)_\(ContentHash.of(target.id).prefix(8))",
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
        }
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
