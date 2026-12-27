import CoreModelKit
import CoreTextKit
import Foundation

extension DeltaExtractor {

    // MARK: - 基于 ExtractionSchema DTO 的强校验解析

    public static func resolveEntityID(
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

    public static func makeDeterministicItemID(
        nodeID: String,
        prefix: String,
        index: Int,
        seed: String
    ) -> String {
        "\(nodeID)_\(prefix)_\(index)_\(ContentHash.of(seed).prefix(8))"
    }

    public struct RelaxedAnchorIndex: Sendable {
        fileprivate let haystack: String
        fileprivate let utf16Starts: [Int]
        fileprivate let utf16Ends: [Int]

        fileprivate init(excerpt: String) {
            var strippedChars: [Character] = []
            var utf16Starts: [Int] = []
            var utf16Ends: [Int] = []
            var utf16Cursor = 0
            for ch in excerpt {
                let chLen = ch.utf16.count
                if !DeltaExtractor.relaxedAnchorIgnoredChars.contains(ch) {
                    for lowerChar in ch.lowercased() {
                        strippedChars.append(lowerChar)
                        utf16Starts.append(utf16Cursor)
                        utf16Ends.append(utf16Cursor + chLen)
                    }
                }
                utf16Cursor += chLen
            }
            self.haystack = String(strippedChars)
            self.utf16Starts = utf16Starts
            self.utf16Ends = utf16Ends
        }
    }

    public struct DeltaParsingContext {
        public let excerpt: String
        public let nodeID: String
        public let pageIndex: Int
        public let baseUTF16Offset: Int
        public let entityLookup: EntityResolver.EntityLookupIndex
        public let idMapping: EntityResolver.ExtractionIDMapping?
        public let newEntityRefs: [String: EntityPage]
        public let shouldResolveEntities: Bool
        public let now: Date
        public let relaxedIndex: RelaxedAnchorIndex

        public init(
            excerpt: String,
            nodeID: String,
            pageIndex: Int,
            baseUTF16Offset: Int,
            entityLookup: EntityResolver.EntityLookupIndex,
            idMapping: EntityResolver.ExtractionIDMapping?,
            newEntityRefs: [String: EntityPage],
            shouldResolveEntities: Bool,
            now: Date,
            relaxedIndex: RelaxedAnchorIndex? = nil
        ) {
            self.excerpt = excerpt
            self.nodeID = nodeID
            self.pageIndex = pageIndex
            self.baseUTF16Offset = baseUTF16Offset
            self.entityLookup = entityLookup
            self.idMapping = idMapping
            self.newEntityRefs = newEntityRefs
            self.shouldResolveEntities = shouldResolveEntities
            self.now = now
            self.relaxedIndex = relaxedIndex ?? RelaxedAnchorIndex(excerpt: excerpt)
        }
    }

    public static func parseFactItems(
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

            guard let canonicalAttr = FactAttribute.canonical(item.attribute) else {
                continue
            }

            let anchor = verifiedAnchor(
                quote: item.quote,
                in: context.excerpt,
                pageIndex: context.pageIndex,
                baseUTF16Offset: context.baseUTF16Offset,
                relaxedIndex: context.relaxedIndex
            )
            // 写前原文证据门控：未命中原文引用的事实拒绝写入活跃账本；无引号的显式撤回应经 negated_fact_ids 提交。
            if anchor == nil {
                ungroundedCount += 1
                continue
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

    public static func sortedActiveBeliefs(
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

    public static func collectRelevantBeliefs(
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

    public static func parseNegatedBeliefIDs(
        _ rawIDs: [String],
        nodeID: String,
        existingBeliefsByCharacter: [String: [EpistemicBelief]],
        idMapping: EntityResolver.ExtractionIDMapping?,
        now: Date
    ) -> [EpistemicBelief] {
        let byID = activeBeliefLookup(from: existingBeliefsByCharacter)
        let targets = resolveNegatedTargets(
            rawIDs,
            prefix: "B",
            mapping: idMapping?.beliefs,
            existingByID: byID,
            id: \.id
        )
        return targets.map { entry in
            let target = entry.target
            return EpistemicBelief(
                id: makeDeterministicItemID(
                    nodeID: nodeID,
                    prefix: "neg_belief",
                    index: entry.index,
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
        }
    }

    public static func resolveNegatedTargets<Item>(
        _ rawIDs: [String],
        prefix: String,
        mapping: EntityResolver.ShortIDBiMap?,
        existingByID: [String: Item],
        id: KeyPath<Item, String>
    ) -> [(index: Int, target: Item)] {
        guard !rawIDs.isEmpty, !existingByID.isEmpty else { return [] }
        var seen = Set<String>()
        var resolved: [(index: Int, target: Item)] = []
        for (index, raw) in rawIDs.enumerated() {
            guard let realID = resolveNegatedID(raw, prefix: prefix, mapping: mapping),
                  let target = existingByID[realID],
                  seen.insert(target[keyPath: id]).inserted else {
                continue
            }
            resolved.append((index: index, target: target))
        }
        return resolved
    }

    private static func resolveNegatedID(
        _ raw: String,
        prefix: String,
        mapping: EntityResolver.ShortIDBiMap?
    ) -> String? {
        if let shortToken = EntityResolver.parseShortIDToken(raw, prefix: prefix),
           let mapped = mapping?.realID(for: shortToken) {
            return mapped
        }
        if mapping == nil || (mapping?.isEmpty ?? true) {
            return raw
        }
        return nil
    }

    public static func parseBeliefItems(
        _ rawBeliefs: [ExtractionSchema.BeliefItemDTO],
        existingBeliefsByCharacter: [String: [EpistemicBelief]],
        context: DeltaParsingContext,
        droppedSpeculativeCount: inout Int
    ) -> [EpistemicBelief] {
        let existingByID = activeBeliefLookup(from: existingBeliefsByCharacter)
        var epistemicBeliefs: [EpistemicBelief] = []

        for (idx, item) in rawBeliefs.enumerated() {
            let matchedExisting = matchedBelief(
                for: item,
                existingByID: existingByID,
                context: context
            )
            let topic = item.topic.isEmpty ? (matchedExisting?.topic ?? "") : item.topic
            guard !topic.isEmpty, !item.believedTruth.isEmpty else {
                continue
            }
            guard let resolvedCharID = resolveBeliefCharacterID(
                for: item,
                matchedExisting: matchedExisting,
                context: context,
                droppedSpeculativeCount: &droppedSpeculativeCount
            ) else {
                continue
            }
            guard let anchor = verifiedAnchor(
                quote: item.quote,
                in: context.excerpt,
                pageIndex: context.pageIndex,
                baseUTF16Offset: context.baseUTF16Offset,
                relaxedIndex: context.relaxedIndex
            ) else {
                droppedSpeculativeCount += 1
                continue
            }

            let supersedesID = supersededBeliefID(
                topic: topic,
                characterID: resolvedCharID,
                matchedExisting: matchedExisting,
                existingBeliefsByCharacter: existingBeliefsByCharacter
            )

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

    private static func matchedBelief(
        for item: ExtractionSchema.BeliefItemDTO,
        existingByID: [String: EpistemicBelief],
        context: DeltaParsingContext
    ) -> EpistemicBelief? {
        guard !item.beliefID.isEmpty else { return nil }
        let shortToken = EntityResolver.parseShortIDToken(item.beliefID, prefix: "B")
        let realID = shortToken.flatMap {
            context.idMapping?.beliefs.realID(for: $0)
        } ?? item.beliefID
        return existingByID[realID]
    }

    private static func resolveBeliefCharacterID(
        for item: ExtractionSchema.BeliefItemDTO,
        matchedExisting: EpistemicBelief?,
        context: DeltaParsingContext,
        droppedSpeculativeCount: inout Int
    ) -> String? {
        if item.characterID.isEmpty {
            return matchedExisting?.characterID
        }
        guard let resolved = resolveEntityID(
            rawID: item.characterID,
            expectedKind: .character,
            shouldResolve: context.shouldResolveEntities,
            lookup: context.entityLookup,
            mapping: context.idMapping,
            newEntityRefs: context.newEntityRefs
        ) else {
            droppedSpeculativeCount += 1
            return nil
        }
        return resolved.id
    }

    private static func supersededBeliefID(
        topic: String,
        characterID: String,
        matchedExisting: EpistemicBelief?,
        existingBeliefsByCharacter: [String: [EpistemicBelief]]
    ) -> String? {
        if let matchedExisting, matchedExisting.characterID == characterID {
            return matchedExisting.id
        }
        return (existingBeliefsByCharacter[characterID] ?? []).first { existing in
            isTopicSupersedingCandidate(existing, incomingTopic: topic)
        }?.id
    }

    private static func isTopicSupersedingCandidate(
        _ existing: EpistemicBelief,
        incomingTopic: String
    ) -> Bool {
        guard !existing.isRetracted else { return false }
        let normTopic = NarrativeText.normalizeName(incomingTopic)
        let existingNorm = NarrativeText.normalizeName(existing.topic)
        guard !normTopic.isEmpty, !existingNorm.isEmpty else { return false }
        if normTopic == existingNorm { return true }
        let shorter = min(normTopic.count, existingNorm.count)
        let longer = max(normTopic.count, existingNorm.count)
        // 仅在短主题足够长且占比 >= 60% 时允许子串覆写，避免「身份」误覆盖「幕后黑手身份」。
        return shorter >= 4
            && Double(shorter) / Double(longer) >= 0.6
            && (existingNorm.contains(normTopic) || normTopic.contains(existingNorm))
    }

    private static let quoteWrapperCharacters = CharacterSet(charactersIn: "「」『』“”\"\"''")

    private static let relaxedAnchorIgnoredChars: Set<Character> = [
        " ", "\t", "\n", "\r", "\u{3000}",
        "，", ",", "。", "、", "；", ";", "：", ":", "！", "!", "？", "?",
        "“", "”", "\"", "‘", "’", "'", "「", "」", "『", "』",
        "（", "(", "）", ")", "—", "–", "-", "…",
    ]

    public static func verifiedAnchor(
        quote: String,
        in excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int,
        relaxedIndex: RelaxedAnchorIndex? = nil
    ) -> TextSpanAnchor? {
        let cleanQuote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuote.isEmpty else { return nil }
        let nsExcerpt = excerpt as NSString

        if let anchor = exactVerifiedAnchor(
            quote: cleanQuote,
            in: nsExcerpt,
            excerpt: excerpt,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset
        ) {
            return anchor
        }

        let stripped = strippedQuote(cleanQuote)
        if !stripped.isEmpty,
           stripped != cleanQuote,
           let anchor = exactVerifiedAnchor(
               quote: stripped,
               in: nsExcerpt,
               excerpt: excerpt,
               pageIndex: pageIndex,
               baseUTF16Offset: baseUTF16Offset
           ) {
            return anchor
        }

        let relaxedQuote = stripped.isEmpty ? cleanQuote : stripped
        let index = relaxedIndex ?? RelaxedAnchorIndex(excerpt: excerpt)
        guard let relaxedRange = relaxedAnchorRange(of: relaxedQuote, in: index) else {
            return nil
        }
        let matchedSlice = nsExcerpt.substring(with: relaxedRange)
        return makeVerifiedAnchor(
            matchedText: matchedSlice,
            range: relaxedRange,
            excerpt: excerpt,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset
        )
    }

    private static func strippedQuote(_ cleanQuote: String) -> String {
        var stripped = cleanQuote.trimmingCharacters(in: quoteWrapperCharacters)
        while stripped.hasSuffix("…") {
            stripped = String(stripped.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while stripped.hasSuffix("...") {
            stripped = String(stripped.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return stripped
    }

    private static func exactVerifiedAnchor(
        quote: String,
        in nsExcerpt: NSString,
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int
    ) -> TextSpanAnchor? {
        let range = nsExcerpt.range(of: quote)
        guard range.location != NSNotFound else { return nil }
        return makeVerifiedAnchor(
            matchedText: quote,
            range: range,
            excerpt: excerpt,
            pageIndex: pageIndex,
            baseUTF16Offset: baseUTF16Offset
        )
    }

    private static func makeVerifiedAnchor(
        matchedText: String,
        range: NSRange,
        excerpt: String,
        pageIndex: Int,
        baseUTF16Offset: Int
    ) -> TextSpanAnchor {
        let paragraph = excerpt
            .components(separatedBy: "\n")
            .first { $0.contains(matchedText) }
        return TextSpanAnchor.make(
            pageIndex: pageIndex,
            utf16Start: baseUTF16Offset + range.location,
            utf16Length: range.length,
            quote: matchedText,
            paragraphText: paragraph ?? matchedText
        )
    }

    /// 对空白与全半角标点容错的原文对齐：仅在去标点后不少于 4 个字符时启用，返回原始 `excerpt` 的 UTF-16 区间。
    private static func relaxedAnchorRange(of quote: String, in index: RelaxedAnchorIndex) -> NSRange? {
        let normalizedQuoteChars = quote.lowercased().filter { !relaxedAnchorIgnoredChars.contains($0) }
        guard normalizedQuoteChars.count >= 4 else { return nil }
        let normalizedQuote = String(normalizedQuoteChars)

        let haystack = index.haystack
        guard let found = haystack.range(of: normalizedQuote) else { return nil }
        let startIndex = haystack.distance(from: haystack.startIndex, to: found.lowerBound)
        let matchCount = haystack.distance(from: found.lowerBound, to: found.upperBound)
        let endIndex = startIndex + matchCount - 1
        guard startIndex >= 0,
              endIndex >= startIndex,
              endIndex < index.utf16Starts.count else {
            return nil
        }
        let startUTF16 = index.utf16Starts[startIndex]
        let endUTF16 = index.utf16Ends[endIndex]
        guard endUTF16 > startUTF16 else { return nil }
        return NSRange(location: startUTF16, length: endUTF16 - startUTF16)
    }

    public static func resolveEntityIDList(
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
        return NarrativeText.deduplicatedNonEmptyStrings(mappedIDs)
    }
}
