import Foundation

extension DeltaExtractor {

    // MARK: - 基于 ExtractionSchema DTO 的强校验解析

    static func parseFactItems(
        _ rawFacts: [ExtractionSchema.FactItemDTO],
        excerpt: String,
        nodeID: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        entityLookup: EntityResolver.EntityLookupIndex,
        idMapping: EntityResolver.ExtractionIDMapping?,
        newEntityRefs: [String: EntityPage],
        shouldResolveEntities: Bool,
        now: Date,
        ungroundedCount: inout Int
    ) -> [WorldFactEvent] {
        var factEvents: [WorldFactEvent] = []
        for (idx, item) in rawFacts.enumerated() {
            guard !item.entityID.isEmpty,
                  !item.attribute.isEmpty,
                  (!item.value.isEmpty || item.retracted) else {
                continue
            }

            let resolvedEntityID: String
            let resolvedEntityKind: EntityKind?
            if shouldResolveEntities {
                switch entityLookup.resolve(
                    rawID: item.entityID,
                    mapping: idMapping,
                    newEntityRefs: newEntityRefs
                ) {
                case .matched(let page):
                    resolvedEntityID = page.id
                    resolvedEntityKind = page.kind
                case .ambiguous, .notFound:
                    ungroundedCount += 1
                    continue
                }
            } else {
                resolvedEntityID = item.entityID
                resolvedEntityKind = nil
            }

            guard let canonicalAttr = WorldFactEvent.canonicalAttribute(
                item.attribute,
                entityKind: resolvedEntityKind
            ) else {
                continue
            }

            let anchor = verifiedAnchor(
                quote: item.quote,
                in: excerpt,
                pageIndex: pageIndex,
                baseUTF16Offset: baseUTF16Offset
            )
            // 写前原文证据门控：未命中原文引用且非撤回事件的推测性事实拒绝写入活跃账本。
            guard let anchor else {
                ungroundedCount += 1
                if !item.retracted {
                    continue
                }
                factEvents.append(
                    WorldFactEvent(
                        id: "\(nodeID)_fact_\(idx)_\(ContentHash.of("\(resolvedEntityID):\(canonicalAttr):\(item.value)").prefix(8))",
                        entityID: resolvedEntityID,
                        attribute: canonicalAttr,
                        value: item.value,
                        nodeID: nodeID,
                        authority: .inferredByAI,
                        quoteAnchor: nil,
                        isRetracted: true,
                        createdAt: now
                    )
                )
                continue
            }
            factEvents.append(
                WorldFactEvent(
                    id: "\(nodeID)_fact_\(idx)_\(ContentHash.of("\(resolvedEntityID):\(canonicalAttr):\(item.value)").prefix(8))",
                    entityID: resolvedEntityID,
                    attribute: canonicalAttr,
                    value: item.value,
                    nodeID: nodeID,
                    authority: .canonProseQuote,
                    quoteAnchor: anchor,
                    isRetracted: item.retracted,
                    createdAt: now
                )
            )
        }
        return factEvents
    }

    static func sortedActiveBeliefs(
        _ beliefs: [EpistemicBelief],
        limit: Int
    ) -> [EpistemicBelief] {
        Array(
            beliefs
                .filter { !$0.isRetracted }
                .sorted { lhs, rhs in
                    if lhs.knowsSecret != rhs.knowsSecret { return !lhs.knowsSecret }
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    return lhs.id < rhs.id
                }
                .prefix(limit)
        )
    }

    static func collectRelevantBeliefs(
        for entities: [EntityPage],
        existingBeliefsByCharacter: [String: [EpistemicBelief]],
        perCharacterLimit: Int
    ) -> [EpistemicBelief] {
        var result: [EpistemicBelief] = []
        for entity in entities where entity.kind == .character {
            result.append(
                contentsOf: sortedActiveBeliefs(
                    existingBeliefsByCharacter[entity.id] ?? [],
                    limit: perCharacterLimit
                )
            )
        }
        return result
    }

    private static func activeBeliefLookup(
        from existingBeliefsByCharacter: [String: [EpistemicBelief]]
    ) -> [String: EpistemicBelief] {
        var byID: [String: EpistemicBelief] = [:]
        for list in existingBeliefsByCharacter.values {
            for belief in list where !belief.isRetracted {
                byID[belief.id] = belief
            }
        }
        return byID
    }

    static func parseNegatedBeliefIDs(
        _ rawIDs: [String],
        nodeID: String,
        existingBeliefsByCharacter: [String: [EpistemicBelief]],
        idMapping: EntityResolver.ExtractionIDMapping?,
        now: Date
    ) -> [EpistemicBelief] {
        guard !rawIDs.isEmpty else { return [] }
        let byID = activeBeliefLookup(from: existingBeliefsByCharacter)

        var seen = Set<String>()
        var retracted: [EpistemicBelief] = []
        for (idx, raw) in rawIDs.enumerated() {
            let shortToken = EntityResolver.parseShortIDToken(raw, prefix: "B")
            let realID: String
            if let shortToken, let mapped = idMapping?.beliefShortToReal[shortToken] {
                realID = mapped
            } else if idMapping == nil || (idMapping?.beliefShortToReal.isEmpty ?? true) {
                realID = raw
            } else {
                continue
            }
            guard let target = byID[realID], seen.insert(target.id).inserted else { continue }
            retracted.append(
                EpistemicBelief(
                    id: "\(nodeID)_neg_belief_\(idx)_\(ContentHash.of(target.id).prefix(8))",
                    characterID: target.characterID,
                    topic: target.topic,
                    believedTruth: target.believedTruth,
                    knowsSecret: target.knowsSecret,
                    authority: .canonProseQuote,
                    updatedAtNodeID: nodeID,
                    quoteAnchor: nil,
                    supersedesBeliefID: target.id,
                    isRetracted: true,
                    updatedAt: now
                )
            )
        }
        return retracted
    }

    static func parseBeliefItems(
        _ rawBeliefs: [ExtractionSchema.BeliefItemDTO],
        excerpt: String,
        nodeID: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        entityLookup: EntityResolver.EntityLookupIndex,
        existingBeliefsByCharacter: [String: [EpistemicBelief]],
        idMapping: EntityResolver.ExtractionIDMapping?,
        newEntityRefs: [String: EntityPage],
        shouldResolveEntities: Bool,
        now: Date,
        droppedSpeculativeCount: inout Int
    ) -> [EpistemicBelief] {
        let existingByID = activeBeliefLookup(from: existingBeliefsByCharacter)
        var epistemicBeliefs: [EpistemicBelief] = []

        for (idx, item) in rawBeliefs.enumerated() {
            let matchedExisting: EpistemicBelief?
            if !item.beliefID.isEmpty {
                let shortToken = EntityResolver.parseShortIDToken(item.beliefID, prefix: "B")
                let realID = shortToken.flatMap { idMapping?.beliefShortToReal[$0] } ?? item.beliefID
                matchedExisting = existingByID[realID]
            } else {
                matchedExisting = nil
            }

            let topic = item.topic.isEmpty ? (matchedExisting?.topic ?? "") : item.topic
            guard !topic.isEmpty, !item.believedTruth.isEmpty else {
                continue
            }

            let resolvedCharID: String
            if item.characterID.isEmpty, let matchedExisting {
                resolvedCharID = matchedExisting.characterID
            } else if item.characterID.isEmpty {
                continue
            } else if shouldResolveEntities {
                // 角色认知严格限定 .character，禁止跨类型回退到地点/物件/世界观。
                switch entityLookup.resolve(
                    rawID: item.characterID,
                    expectedKind: .character,
                    mapping: idMapping,
                    newEntityRefs: newEntityRefs
                ) {
                case .matched(let page):
                    resolvedCharID = page.id
                case .ambiguous, .notFound:
                    droppedSpeculativeCount += 1
                    continue
                }
            } else {
                resolvedCharID = item.characterID
            }

            guard let anchor = verifiedAnchor(
                quote: item.quote,
                in: excerpt,
                pageIndex: pageIndex,
                baseUTF16Offset: baseUTF16Offset
            ) else {
                droppedSpeculativeCount += 1
                continue
            }

            let supersedesID: String?
            if let matchedExisting, matchedExisting.characterID == resolvedCharID {
                supersedesID = matchedExisting.id
            } else {
                let normTopic = EntityResolver.normalizeName(topic)
                supersedesID = (existingBeliefsByCharacter[resolvedCharID] ?? []).first { existing in
                    guard !existing.isRetracted else { return false }
                    let existingNorm = EntityResolver.normalizeName(existing.topic)
                    guard !normTopic.isEmpty, !existingNorm.isEmpty else { return false }
                    if normTopic == existingNorm { return true }
                    let shorter = min(normTopic.count, existingNorm.count)
                    let longer = max(normTopic.count, existingNorm.count)
                    // 仅在短主题足够长且占比 >= 60% 时允许子串覆写，避免「身份」误覆盖「幕后黑手身份」。
                    return shorter >= 4
                        && Double(shorter) / Double(longer) >= 0.6
                        && (existingNorm.contains(normTopic) || normTopic.contains(existingNorm))
                }?.id
            }

            epistemicBeliefs.append(
                EpistemicBelief(
                    id: "\(nodeID)_belief_\(idx)_\(ContentHash.of("\(resolvedCharID):\(topic)").prefix(8))",
                    characterID: resolvedCharID,
                    topic: topic,
                    believedTruth: item.believedTruth,
                    knowsSecret: item.knowsSecret,
                    authority: .canonProseQuote,
                    updatedAtNodeID: nodeID,
                    quoteAnchor: anchor,
                    supersedesBeliefID: supersedesID,
                    isRetracted: false,
                    updatedAt: now
                )
            )
        }
        return epistemicBeliefs
    }

    static func parseThreadItems(
        _ rawThreads: [ExtractionSchema.ThreadItemDTO],
        excerpt: String,
        nodeID: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        entityLookup: EntityResolver.EntityLookupIndex,
        idMapping: EntityResolver.ExtractionIDMapping?,
        newEntityRefs: [String: EntityPage],
        shouldResolveEntities: Bool,
        now: Date,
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
            let threadID = shortToken.flatMap { idMapping?.threadShortToReal[$0] } ?? item.threadID
            let recurrence: RecurrenceKind? = item.recurrence.isEmpty
                ? nil
                : (item.recurrence == "recurring" ? .recurring : .once)

            let resolvedRelatedIDs: [String]?
            if let rawRelatedIDs = item.relatedEntityIDs, shouldResolveEntities {
                var mappedIDs: [String] = []
                for token in rawRelatedIDs {
                    if case .matched(let page) = entityLookup.resolve(
                        rawID: token,
                        mapping: idMapping,
                        newEntityRefs: newEntityRefs
                    ) {
                        mappedIDs.append(page.id)
                    }
                }
                resolvedRelatedIDs = EntityResolver.deduplicatedNonEmptyStrings(mappedIDs)
            } else {
                resolvedRelatedIDs = item.relatedEntityIDs
            }

            let anchor = verifiedAnchor(
                quote: item.quote,
                in: excerpt,
                pageIndex: pageIndex,
                baseUTF16Offset: baseUTF16Offset
            )
            let authority: AuthorityRank = anchor != nil ? .canonProseQuote : .inferredByAI

            threadEvents.append(
                ProspectiveThreadEvent(
                    id: "\(nodeID)_thread_\(idx)_\(threadID)",
                    threadID: threadID,
                    kind: kind,
                    goal: item.goal,
                    activationCue: item.activationCue,
                    recurrence: recurrence,
                    relatedEntityIDs: resolvedRelatedIDs,
                    evidenceAnchor: anchor,
                    authority: authority,
                    nodeID: nodeID,
                    createdAt: now
                )
            )
        }
        return threadEvents
    }

    static func parseSceneTransition(from raw: ExtractionSchema.SceneTransitionDTO?) -> SceneTransitionSignal? {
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

    static func prioritizeActiveEvents(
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

    static func parseNewEntityItems(
        _ rawEntities: [ExtractionSchema.EntityItemDTO],
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        knownEntities: [EntityPage],
        idMapping: EntityResolver.ExtractionIDMapping?,
        now: Date
    ) -> (upserts: [EntityPage], newEntityRefs: [String: EntityPage], droppedCount: Int) {
        guard !rawEntities.isEmpty else { return ([], [:], 0) }

        var lookupIndex = EntityResolver.EntityLookupIndex(pages: knownEntities)
        var usedIDs = Set(knownEntities.map(\.id))
        var upsertsByID: [String: EntityPage] = [:]
        var orderedUpsertIDs: [String] = []
        var newEntityRefs: [String: EntityPage] = [:]
        var droppedCount = 0

        for item in rawEntities {
            let name = item.name
            guard !name.isEmpty else { continue }
            if EntityResolver.isGenericRoleTerm(name) {
                droppedCount += 1
                continue
            }

            let kind = EntityExtractor.parseKind(item.kind) ?? .character
            let incomingIdentity = !item.identity.isEmpty ? item.identity : item.summary
            let sanitizedIncomingAliases = EntityResolver.sanitizedAliases(item.aliases, canonicalName: name)
            let triggerKeywords = item.triggerKeywords.filter {
                EntityResolver.normalizeName($0) != EntityResolver.normalizeName(name)
            }

            switch lookupIndex.resolve(
                rawID: item.id,
                name: name,
                aliases: sanitizedIncomingAliases,
                expectedKind: kind,
                mapping: idMapping,
                newEntityRefs: newEntityRefs
            ) {
            case .matched(var existing):
                // 仅补充显式非泛称 aliases 与空缺身份，不将不同真名写入已有实体的 aliases。
                if existing.isLocked {
                    registerNewEntityRef(name: name, aliases: sanitizedIncomingAliases, page: existing, into: &newEntityRefs)
                    continue
                }
                let mergedAliases = EntityResolver.sanitizedAliases(
                    existing.aliases + sanitizedIncomingAliases,
                    canonicalName: existing.name
                )
                let mergedKeywords = EntityResolver.deduplicatedNonEmptyStrings(
                    existing.triggerKeywords + triggerKeywords
                )
                let mergedIdentity = existing.identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? EntityResolver.trimToSentenceBoundary(incomingIdentity, maxLength: 160)
                    : existing.identity
                let changed = mergedAliases != existing.aliases
                    || mergedKeywords != existing.triggerKeywords
                    || mergedIdentity != existing.identity
                if changed {
                    existing.aliases = mergedAliases
                    existing.triggerKeywords = mergedKeywords
                    existing.identity = mergedIdentity
                    existing.updatedAt = now
                    lookupIndex.register(existing)
                    if upsertsByID[existing.id] == nil {
                        orderedUpsertIDs.append(existing.id)
                    }
                    upsertsByID[existing.id] = existing
                }
                registerNewEntityRef(name: name, aliases: sanitizedIncomingAliases, page: existing, into: &newEntityRefs)

            case .ambiguous:
                droppedCount += 1

            case .notFound:
                let groundedByName = !excerpt.isEmpty && excerpt.localizedCaseInsensitiveContains(name)
                let groundedByQuote = verifiedAnchor(
                    quote: item.quote,
                    in: excerpt,
                    pageIndex: pageIndex,
                    baseUTF16Offset: baseUTF16Offset
                ) != nil
                guard groundedByName || groundedByQuote else { continue }

                let entityID = EntityExtractor.makeDeterministicEntityID(
                    kind: kind,
                    name: name,
                    usedIDs: &usedIDs
                )
                let created = EntityPage(
                    id: entityID,
                    kind: kind,
                    name: name,
                    aliases: sanitizedIncomingAliases,
                    triggerKeywords: triggerKeywords,
                    identity: EntityResolver.trimToSentenceBoundary(incomingIdentity, maxLength: 160),
                    enabled: true,
                    updatedAt: now
                )
                lookupIndex.register(created)
                orderedUpsertIDs.append(entityID)
                upsertsByID[entityID] = created
                registerNewEntityRef(name: name, aliases: sanitizedIncomingAliases, page: created, into: &newEntityRefs)
            }
        }

        let upserts = orderedUpsertIDs.compactMap { upsertsByID[$0] }
        return (upserts, newEntityRefs, droppedCount)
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

    static func parseEventItems(
        _ rawEvents: [ExtractionSchema.EventItemDTO],
        excerpt: String,
        nodeID: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        entityLookup: EntityResolver.EntityLookupIndex,
        idMapping: EntityResolver.ExtractionIDMapping?,
        newEntityRefs: [String: EntityPage],
        activeEvents: [EpisodicEvent],
        now: Date,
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
            let mappedEventID = shortToken.flatMap { idMapping?.eventShortToReal[$0] } ?? ""
            let existing: EpisodicEvent? = (!mappedEventID.isEmpty ? activeEventsByID[mappedEventID] : nil)
                ?? (!item.id.isEmpty ? activeEventsByID[item.id] : nil)
                ?? activeEventsByLowerTitle[item.title.lowercased()]

            let anchor = verifiedAnchor(
                quote: item.quote,
                in: excerpt,
                pageIndex: pageIndex,
                baseUTF16Offset: baseUTF16Offset
            )
            let matchesTitle = !excerpt.isEmpty && excerpt.localizedCaseInsensitiveContains(item.title)
            // 无论新建还是延续旧事件，均须命中原文 quote 或正文包含标题，防止无凭据污染已有事件。
            guard anchor != nil || matchesTitle else {
                droppedSpeculativeCount += 1
                continue
            }

            let status: EpisodicEventStatus = item.status == "resolved" ? .resolved : .ongoing

            // 事件参与者严格限定 .character，防止地点/物件/世界观混入人物参与表。
            var resolvedParticipants: [String] = []
            for token in item.participants {
                if case .matched(let page) = entityLookup.resolve(
                    rawID: token,
                    expectedKind: .character,
                    mapping: idMapping,
                    newEntityRefs: newEntityRefs
                ) {
                    resolvedParticipants.append(page.id)
                }
            }
            let participantIDs = EntityResolver.deduplicatedNonEmptyStrings(resolvedParticipants)

            // 未命中已有事件时一律本地生成确定性 ID，禁止采纳模型自由填写的未知 ID 导致跨段撞车。
            let resolvedID = existing?.id
                ?? "\(nodeID)_evt_\(idx)_\(ContentHash.of(item.title).prefix(8))"
            let authority: AuthorityRank = anchor != nil ? .canonProseQuote : .inferredByAI
            let firstSeenOffset = existing?.firstSeenUTF16Offset ?? anchor?.utf16Start ?? baseUTF16Offset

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
                    nodeID: nodeID,
                    updatedAt: now
                )
            )
        }
        return events
    }

    private static let quoteWrapperCharacters = CharacterSet(charactersIn: "「」『』“”\"\"''")

    private static let relaxedAnchorIgnoredChars: Set<Character> = [
        " ", "\t", "\n", "\r", "\u{3000}",
        "，", ",", "。", "、", "；", ";", "：", ":", "！", "!", "？", "?",
        "“", "”", "\"", "‘", "’", "'", "「", "」", "『", "』",
        "（", "(", "）", ")", "—", "–", "-", "…",
    ]

    static func verifiedAnchor(
        quote: String,
        in excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int
    ) -> TextSpanAnchor? {
        let cleanQuote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuote.isEmpty else { return nil }
        let nsExcerpt = excerpt as NSString

        let exactRange = nsExcerpt.range(of: cleanQuote)
        if exactRange.location != NSNotFound {
            let paragraph = excerpt
                .components(separatedBy: "\n")
                .first { $0.contains(cleanQuote) }
            return TextSpanAnchor.make(
                pageIndex: pageIndex,
                utf16Start: baseUTF16Offset + exactRange.location,
                utf16Length: exactRange.length,
                quote: cleanQuote,
                paragraphText: paragraph ?? cleanQuote
            )
        }

        var stripped = cleanQuote.trimmingCharacters(in: quoteWrapperCharacters)
        while stripped.hasSuffix("…") {
            stripped = String(stripped.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while stripped.hasSuffix("...") {
            stripped = String(stripped.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !stripped.isEmpty && stripped != cleanQuote {
            let strippedRange = nsExcerpt.range(of: stripped)
            if strippedRange.location != NSNotFound {
                let paragraph = excerpt
                    .components(separatedBy: "\n")
                    .first { $0.contains(stripped) }
                return TextSpanAnchor.make(
                    pageIndex: pageIndex,
                    utf16Start: baseUTF16Offset + strippedRange.location,
                    utf16Length: strippedRange.length,
                    quote: stripped,
                    paragraphText: paragraph ?? stripped
                )
            }
        }

        if let relaxedRange = relaxedAnchorRange(of: stripped.isEmpty ? cleanQuote : stripped, in: excerpt) {
            let matchedSlice = nsExcerpt.substring(with: relaxedRange)
            let paragraph = excerpt
                .components(separatedBy: "\n")
                .first { $0.contains(matchedSlice) }
            return TextSpanAnchor.make(
                pageIndex: pageIndex,
                utf16Start: baseUTF16Offset + relaxedRange.location,
                utf16Length: relaxedRange.length,
                quote: matchedSlice,
                paragraphText: paragraph ?? matchedSlice
            )
        }

        return nil
    }

    /// 对空白与全半角标点容错的原文对齐：仅在去标点后不少于 4 个字符时启用，返回原始 `excerpt` 的 UTF-16 区间。
    private static func relaxedAnchorRange(of quote: String, in excerpt: String) -> NSRange? {
        let normalizedQuoteChars = quote.lowercased().filter { !relaxedAnchorIgnoredChars.contains($0) }
        guard normalizedQuoteChars.count >= 4 else { return nil }
        let normalizedQuote = String(normalizedQuoteChars)

        var strippedChars: [Character] = []
        var utf16Starts: [Int] = []
        var utf16Ends: [Int] = []
        var utf16Cursor = 0
        for ch in excerpt {
            let chLen = ch.utf16.count
            if !relaxedAnchorIgnoredChars.contains(ch) {
                for lowerChar in ch.lowercased() {
                    strippedChars.append(lowerChar)
                    utf16Starts.append(utf16Cursor)
                    utf16Ends.append(utf16Cursor + chLen)
                }
            }
            utf16Cursor += chLen
        }

        let haystack = String(strippedChars)
        guard let found = haystack.range(of: normalizedQuote) else { return nil }
        let startIndex = haystack.distance(from: haystack.startIndex, to: found.lowerBound)
        let matchCount = haystack.distance(from: found.lowerBound, to: found.upperBound)
        let endIndex = startIndex + matchCount - 1
        guard startIndex >= 0,
              endIndex >= startIndex,
              endIndex < utf16Starts.count else {
            return nil
        }
        let startUTF16 = utf16Starts[startIndex]
        let endUTF16 = utf16Ends[endIndex]
        guard endUTF16 > startUTF16 else { return nil }
        return NSRange(location: startUTF16, length: endUTF16 - startUTF16)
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
