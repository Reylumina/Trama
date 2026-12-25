import Foundation

extension DeltaExtractor {

    // MARK: - 基于 ExtractionSchema DTO 的强校验解析

    static func resolveEntityID(
        rawID: String,
        expectedKind: EntityKind? = nil,
        shouldResolve: Bool,
        lookup: EntityResolver.EntityLookupIndex,
        mapping: EntityResolver.ExtractionIDMapping?,
        newEntityRefs: [String: EntityPage]
    ) -> (id: String, kind: EntityKind?)? {
        guard shouldResolve else {
            return (id: rawID, kind: nil)
        }
        switch lookup.resolve(
            rawID: rawID,
            expectedKind: expectedKind,
            mapping: mapping,
            newEntityRefs: newEntityRefs
        ) {
        case .matched(let page):
            return (id: page.id, kind: page.kind)
        case .ambiguous, .notFound:
            return nil
        }
    }

    static func makeDeterministicItemID(
        nodeID: String,
        prefix: String,
        index: Int,
        seed: String
    ) -> String {
        "\(nodeID)_\(prefix)_\(index)_\(ContentHash.of(seed).prefix(8))"
    }

    struct DeltaParsingContext {
        let excerpt: String
        let nodeID: String
        let pageIndex: Int
        let baseUTF16Offset: Int
        let entityLookup: EntityResolver.EntityLookupIndex
        let idMapping: EntityResolver.ExtractionIDMapping?
        let newEntityRefs: [String: EntityPage]
        let shouldResolveEntities: Bool
        let now: Date
    }

    static func parseFactItems(
        _ rawFacts: [ExtractionSchema.FactItemDTO],
        context: DeltaParsingContext,
        ungroundedCount: inout Int
    ) -> [WorldFactEvent] {
        var factEvents: [WorldFactEvent] = []
        for (idx, item) in rawFacts.enumerated() {
            guard !item.entityID.isEmpty,
                  !item.attribute.isEmpty,
                  (!item.value.isEmpty || item.retracted) else {
                continue
            }

            guard let resolved = resolveEntityID(
                rawID: item.entityID,
                shouldResolve: context.shouldResolveEntities,
                lookup: context.entityLookup,
                mapping: context.idMapping,
                newEntityRefs: context.newEntityRefs
            ) else {
                ungroundedCount += 1
                continue
            }

            guard let canonicalAttr = WorldFactEvent.canonicalAttribute(
                item.attribute,
                entityKind: resolved.kind
            ) else {
                continue
            }

            let anchor = verifiedAnchor(
                quote: item.quote,
                in: context.excerpt,
                pageIndex: context.pageIndex,
                baseUTF16Offset: context.baseUTF16Offset
            )
            // 写前原文证据门控：未命中原文引用且非撤回事件的推测性事实拒绝写入活跃账本。
            if anchor == nil {
                ungroundedCount += 1
                if !item.retracted { continue }
            }
            factEvents.append(
                WorldFactEvent(
                    id: makeDeterministicItemID(
                        nodeID: context.nodeID,
                        prefix: "fact",
                        index: idx,
                        seed: "\(resolved.id):\(canonicalAttr):\(item.value)"
                    ),
                    entityID: resolved.id,
                    attribute: canonicalAttr,
                    value: item.value,
                    nodeID: context.nodeID,
                    authority: anchor != nil ? .canonProseQuote : .inferredByAI,
                    quoteAnchor: anchor,
                    isRetracted: item.retracted,
                    createdAt: context.now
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
                    id: makeDeterministicItemID(
                        nodeID: nodeID,
                        prefix: "neg_belief",
                        index: idx,
                        seed: target.id
                    ),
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
        existingBeliefsByCharacter: [String: [EpistemicBelief]],
        context: DeltaParsingContext,
        droppedSpeculativeCount: inout Int
    ) -> [EpistemicBelief] {
        let existingByID = activeBeliefLookup(from: existingBeliefsByCharacter)
        var epistemicBeliefs: [EpistemicBelief] = []

        for (idx, item) in rawBeliefs.enumerated() {
            let matchedExisting: EpistemicBelief?
            if !item.beliefID.isEmpty {
                let shortToken = EntityResolver.parseShortIDToken(item.beliefID, prefix: "B")
                let realID = shortToken.flatMap { context.idMapping?.beliefShortToReal[$0] } ?? item.beliefID
                matchedExisting = existingByID[realID]
            } else {
                matchedExisting = nil
            }

            let topic = item.topic.isEmpty ? (matchedExisting?.topic ?? "") : item.topic
            guard !topic.isEmpty, !item.believedTruth.isEmpty else {
                continue
            }

            let resolvedCharID: String
            if item.characterID.isEmpty {
                guard let matchedExisting else { continue }
                resolvedCharID = matchedExisting.characterID
            } else if let resolved = resolveEntityID(
                rawID: item.characterID,
                expectedKind: .character,
                shouldResolve: context.shouldResolveEntities,
                lookup: context.entityLookup,
                mapping: context.idMapping,
                newEntityRefs: context.newEntityRefs
            ) {
                // 角色认知严格限定 .character，禁止跨类型回退到地点/物件/世界观。
                resolvedCharID = resolved.id
            } else {
                droppedSpeculativeCount += 1
                continue
            }

            guard let anchor = verifiedAnchor(
                quote: item.quote,
                in: context.excerpt,
                pageIndex: context.pageIndex,
                baseUTF16Offset: context.baseUTF16Offset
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
                    id: makeDeterministicItemID(
                        nodeID: context.nodeID,
                        prefix: "belief",
                        index: idx,
                        seed: "\(resolvedCharID):\(topic)"
                    ),
                    characterID: resolvedCharID,
                    topic: topic,
                    believedTruth: item.believedTruth,
                    knowsSecret: item.knowsSecret,
                    authority: .canonProseQuote,
                    updatedAtNodeID: context.nodeID,
                    quoteAnchor: anchor,
                    supersedesBeliefID: supersedesID,
                    isRetracted: false,
                    updatedAt: context.now
                )
            )
        }
        return epistemicBeliefs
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

    static func resolveEntityIDList(
        _ rawTokens: [String]?,
        expectedKind: EntityKind? = nil,
        shouldResolve: Bool,
        lookup: EntityResolver.EntityLookupIndex,
        mapping: EntityResolver.ExtractionIDMapping?,
        newEntityRefs: [String: EntityPage]
    ) -> [String]? {
        guard let rawTokens, shouldResolve else { return rawTokens }
        let mappedIDs = rawTokens.compactMap { token in
            resolveEntityID(
                rawID: token,
                expectedKind: expectedKind,
                shouldResolve: true,
                lookup: lookup,
                mapping: mapping,
                newEntityRefs: newEntityRefs
            )?.id
        }
        return EntityResolver.deduplicatedNonEmptyStrings(mappedIDs)
    }
}
