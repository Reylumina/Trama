import Foundation
import NaturalLanguage

/// 实体解析、短序号映射、泛称过滤、句级追加与候选去重的纯本地确定性辅助工具。
enum EntityResolver {

    // MARK: - 请求级 Short-ID 映射

    struct ExtractionIDMapping: Hashable {
        var entityShortToReal: [String: String]
        var entityRealToShort: [String: String]
        var eventShortToReal: [String: String]
        var eventRealToShort: [String: String]
        var threadShortToReal: [String: String]
        var threadRealToShort: [String: String]
        var factShortToReal: [String: String] = [:]
        var factRealToShort: [String: String] = [:]
        var beliefShortToReal: [String: String] = [:]
        var beliefRealToShort: [String: String] = [:]

        var isEmpty: Bool {
            entityShortToReal.isEmpty
                && eventShortToReal.isEmpty
                && threadShortToReal.isEmpty
                && factShortToReal.isEmpty
                && beliefShortToReal.isEmpty
        }

        static func build(
            entities: [EntityPage],
            events: [EpisodicEvent] = [],
            threads: [ProspectiveThread] = [],
            facts: [WorldFactEvent] = [],
            beliefs: [EpistemicBelief] = []
        ) -> ExtractionIDMapping {
            var eShortToReal: [String: String] = [:]
            var eRealToShort: [String: String] = [:]
            for (idx, entity) in entities.enumerated() where !entity.id.isEmpty {
                let short = "E\(idx + 1)"
                eShortToReal[short] = entity.id
                eRealToShort[entity.id] = short
            }

            var evShortToReal: [String: String] = [:]
            var evRealToShort: [String: String] = [:]
            for (idx, event) in events.enumerated() where !event.id.isEmpty {
                let short = "EV\(idx + 1)"
                evShortToReal[short] = event.id
                evRealToShort[event.id] = short
            }

            var tShortToReal: [String: String] = [:]
            var tRealToShort: [String: String] = [:]
            for (idx, thread) in threads.enumerated() where !thread.id.isEmpty {
                let short = "T\(idx + 1)"
                tShortToReal[short] = thread.id
                tRealToShort[thread.id] = short
            }

            var fShortToReal: [String: String] = [:]
            var fRealToShort: [String: String] = [:]
            for (idx, fact) in facts.enumerated() where !fact.id.isEmpty {
                let short = "F\(idx + 1)"
                fShortToReal[short] = fact.id
                fRealToShort[fact.id] = short
            }

            var bShortToReal: [String: String] = [:]
            var bRealToShort: [String: String] = [:]
            for (idx, belief) in beliefs.enumerated() where !belief.id.isEmpty {
                let short = "B\(idx + 1)"
                bShortToReal[short] = belief.id
                bRealToShort[belief.id] = short
            }

            return ExtractionIDMapping(
                entityShortToReal: eShortToReal,
                entityRealToShort: eRealToShort,
                eventShortToReal: evShortToReal,
                eventRealToShort: evRealToShort,
                threadShortToReal: tShortToReal,
                threadRealToShort: tRealToShort,
                factShortToReal: fShortToReal,
                factRealToShort: fRealToShort,
                beliefShortToReal: bShortToReal,
                beliefRealToShort: bRealToShort
            )
        }
    }

    // MARK: - 歧义感知实体查找表

    enum EntityLookupResult: Equatable {
        case matched(EntityPage)
        case ambiguous([EntityPage])
        case notFound
    }

    struct EntityLookupIndex {
        private(set) var byID: [String: EntityPage] = [:]
        private var byNormalizedName: [EntityKind: [String: [EntityPage]]] = [:]
        private var byNormalizedAlias: [EntityKind: [String: [EntityPage]]] = [:]
        private var globalByNormalizedName: [String: [EntityPage]] = [:]
        private var globalByNormalizedAlias: [String: [EntityPage]] = [:]

        init(pages: [EntityPage]) {
            for page in pages {
                register(page)
            }
        }

        mutating func register(_ page: EntityPage) {
            guard !page.id.isEmpty else { return }
            if let old = byID[page.id] {
                removeFromBuckets(old)
            }
            byID[page.id] = page

            let nameKey = EntityResolver.normalizeName(page.name)
            if !nameKey.isEmpty {
                Self.appendUnique(page, into: &byNormalizedName[page.kind, default: [:]][nameKey, default: []])
                Self.appendUnique(page, into: &globalByNormalizedName[nameKey, default: []])
            }
            for alias in page.aliases {
                let aliasKey = EntityResolver.normalizeName(alias)
                guard !aliasKey.isEmpty,
                      aliasKey != nameKey,
                      !EntityResolver.isGenericRoleTerm(alias) else { continue }
                Self.appendUnique(page, into: &byNormalizedAlias[page.kind, default: [:]][aliasKey, default: []])
                Self.appendUnique(page, into: &globalByNormalizedAlias[aliasKey, default: []])
            }
        }

        private func resolveByID(
            _ cleanID: String,
            cleanName: String,
            expectedKind: EntityKind?,
            mapping: ExtractionIDMapping?,
            newEntityRefs: [String: EntityPage]
        ) -> EntityPage? {
            // 1. 请求级短编号（如 E1 / [E1] / E1（林清羽））：必须交叉校验类型与姓名兼容性。
            if let shortToken = EntityResolver.parseShortIDToken(cleanID, prefix: "E"),
               let realID = mapping?.entityShortToReal[shortToken],
               let mapped = byID[realID],
               isCompatible(mapped, expectedKind: expectedKind, cleanName: cleanName) {
                return mapped
            }

            // 2. 本轮新建实体引用（如 NEW:林清寒）
            if cleanID.lowercased().hasPrefix("new:") {
                let refKey = EntityResolver.normalizeName(String(cleanID.dropFirst(4)))
                if !refKey.isEmpty,
                   let created = newEntityRefs[refKey],
                   expectedKind == nil || created.kind == expectedKind {
                    return created
                }
            }

            // 3. 精确持久化 ID：同样校验类型与姓名兼容性。
            if let exactByID = byID[cleanID],
               isCompatible(exactByID, expectedKind: expectedKind, cleanName: cleanName) {
                return exactByID
            }
            return nil
        }

        private func isCompatible(
            _ page: EntityPage,
            expectedKind: EntityKind?,
            cleanName: String
        ) -> Bool {
            let kindOK = expectedKind == nil || page.kind == expectedKind
            let nameOK = cleanName.isEmpty || EntityResolver.isNameCompatible(cleanName, with: page)
            return kindOK && nameOK
        }

        func resolve(
            rawID: String? = nil,
            name: String? = nil,
            aliases: [String] = [],
            expectedKind: EntityKind? = nil,
            mapping: ExtractionIDMapping? = nil,
            newEntityRefs: [String: EntityPage] = [:]
        ) -> EntityLookupResult {
            let cleanID = (rawID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanName = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if !cleanID.isEmpty,
               let matched = resolveByID(
                   cleanID,
                   cleanName: cleanName,
                   expectedKind: expectedKind,
                   mapping: mapping,
                   newEntityRefs: newEntityRefs
               ) {
                return .matched(matched)
            }

            let effectiveName = cleanName.isEmpty ? cleanID : cleanName
            let nameKey = EntityResolver.normalizeName(effectiveName)

            if !nameKey.isEmpty,
               let created = newEntityRefs[nameKey],
               expectedKind == nil || created.kind == expectedKind {
                return .matched(created)
            }

            if let expectedKind {
                return resolveWithExpectedKind(
                    expectedKind: expectedKind,
                    effectiveName: effectiveName,
                    nameKey: nameKey
                )
            }

            if !nameKey.isEmpty {
                if let nameHits = globalByNormalizedName[nameKey], !nameHits.isEmpty {
                    return uniqueOrAmbiguous(nameHits)
                }
                if !EntityResolver.isGenericRoleTerm(effectiveName),
                   let aliasHits = globalByNormalizedAlias[nameKey],
                   !aliasHits.isEmpty {
                    return uniqueOrAmbiguous(aliasHits)
                }
            }

            _ = aliases
            return .notFound
        }

        private func resolveWithExpectedKind(
            expectedKind: EntityKind,
            effectiveName: String,
            nameKey: String
        ) -> EntityLookupResult {
            guard !nameKey.isEmpty else { return .notFound }
            if let nameHits = byNormalizedName[expectedKind]?[nameKey], !nameHits.isEmpty {
                return uniqueOrAmbiguous(nameHits)
            }
            if !EntityResolver.isGenericRoleTerm(effectiveName),
               let aliasHits = byNormalizedAlias[expectedKind]?[nameKey],
               !aliasHits.isEmpty {
                return uniqueOrAmbiguous(aliasHits)
            }
            // 不使用 incoming aliases 反查已有实体，避免共享称谓把不同人物强行合并。
            return .notFound
        }

        private func uniqueOrAmbiguous(_ hits: [EntityPage]) -> EntityLookupResult {
            var unique: [EntityPage] = []
            var seen = Set<String>()
            for item in hits where seen.insert(item.id).inserted {
                unique.append(item)
            }
            if unique.count == 1, let first = unique.first {
                return .matched(first)
            }
            if unique.count > 1 {
                return .ambiguous(unique)
            }
            return .notFound
        }

        private static func appendUnique(_ page: EntityPage, into bucket: inout [EntityPage]) {
            if let existingIndex = bucket.firstIndex(where: { $0.id == page.id }) {
                bucket[existingIndex] = page
            } else {
                bucket.append(page)
            }
        }

        private mutating func removeFromBuckets(_ page: EntityPage) {
            let nameKey = EntityResolver.normalizeName(page.name)
            if !nameKey.isEmpty {
                byNormalizedName[page.kind]?[nameKey]?.removeAll { $0.id == page.id }
                globalByNormalizedName[nameKey]?.removeAll { $0.id == page.id }
            }
            for alias in page.aliases {
                let aliasKey = EntityResolver.normalizeName(alias)
                guard !aliasKey.isEmpty else { continue }
                byNormalizedAlias[page.kind]?[aliasKey]?.removeAll { $0.id == page.id }
                globalByNormalizedAlias[aliasKey]?.removeAll { $0.id == page.id }
            }
        }
    }

    // MARK: - 按分类隔离的候选实体去重与合并

    struct EntityDedupeSuggestion: Equatable {
        var sourceID: String
        var targetID: String
        var canonicalName: String
        var extraAliases: [String]
    }

    static func buildDedupeMessages(
        kind: EntityKind,
        candidates: [EntityPage],
        existing: [EntityPage]
    ) -> (messages: [LLMMessage], candidateIDs: [String], existingIDs: [String])? {
        let sameKindCandidates = candidates.filter { $0.kind == kind && !$0.id.isEmpty }
        let sameKindExisting = existing.filter { $0.kind == kind && !$0.id.isEmpty }
        guard sameKindCandidates.count >= 2 || (!sameKindCandidates.isEmpty && !sameKindExisting.isEmpty) else {
            return nil
        }

        let rankedExisting = prioritizeExistingForDedupe(
            sameKindExisting,
            against: sameKindCandidates,
            limit: 40
        )

        let candidateIDs = sameKindCandidates.map(\.id)
        let existingIDs = rankedExisting.map(\.id)

        let systemPrompt = """
        【任务】
        核对同分类下的「本轮新增候选」之间，以及候选与「已有档案」之间是否指代同一对象或同一人物。

        【输出格式】
        仅返回严格 JSON 对象（不输出解释文字或额外键名）：
        {"resolutions":[{"id":0,"duplicate_candidate_id":-1,"merge_with_new_id":-1,"canonical_name":"","aliases":[]}]}

        【硬性约束】
        1. 每个候选 `id`（0 至 \(sameKindCandidates.count - 1)）最多出现一次。
        2. 仅当确认为同一实体（本名与别称、简称、头衔变体且身份描述兼容）时才合并；名称相似但实为不同个体或存在不确定性时，必须保持 `duplicate_candidate_id: -1` 且 `merge_with_new_id: -1`。
        3. 若命中「已有档案」，将对应 `candidate_id` 填入 `duplicate_candidate_id` 并保持 `merge_with_new_id: -1`，不要修改已有档案名称。
        4. 若未命中「已有档案」，但与更小序号的本轮候选为同一实体，保持 `duplicate_candidate_id: -1` 并将该更小序号 `id` 填入 `merge_with_new_id`。
        5. 严禁把无归属泛称或称谓（如师父、黑衣人、掌柜、哥哥、医生、警官）作为合并依据。
        """

        var userLines: [String] = ["【实体分类】\(kind.displayName)（\(kind.rawValue)）", "【本轮新增候选】"]
        for (idx, page) in sameKindCandidates.enumerated() {
            userLines.append("- id=\(idx) | \(formatPageLine(page))")
        }
        if !rankedExisting.isEmpty {
            userLines.append("【已有档案（只读参考）】")
            for (idx, page) in rankedExisting.enumerated() {
                userLines.append("- candidate_id=\(idx) | \(formatPageLine(page))")
            }
        } else {
            userLines.append("【已有档案（只读参考）】无")
        }

        return (
            messages: [.system(systemPrompt), .user(userLines.joined(separator: "\n"))],
            candidateIDs: candidateIDs,
            existingIDs: existingIDs
        )
    }

    static func parseDedupeResponse(
        from raw: String,
        candidateIDs: [String],
        existingIDs: [String]
    ) -> [EntityDedupeSuggestion]? {
        guard !candidateIDs.isEmpty,
              let dto = try? ExtractionSchema.decode(ExtractionSchema.DedupeResponseDTO.self, from: raw),
              let list = dto.resolutions else {
            return nil
        }

        var rawByIndex: [Int: (dupExisting: Int, mergeNew: Int, canonical: String, aliases: [String])] = [:]
        for item in list {
            guard let id = item.id,
                  candidateIDs.indices.contains(id),
                  rawByIndex[id] == nil else {
                continue
            }
            let dupExisting = item.duplicateCandidateID
            let mergeNew = item.mergeWithNewID
            // 单条索引越界时跳过该项，避免因局部格式瑕疵整批丢弃有效去重结果。
            if dupExisting >= 0, !existingIDs.indices.contains(dupExisting) {
                continue
            }
            if mergeNew >= 0, (!candidateIDs.indices.contains(mergeNew) || mergeNew == id) {
                continue
            }
            rawByIndex[id] = (dupExisting, mergeNew, item.canonicalName, item.aliases)
        }

        guard !rawByIndex.isEmpty else {
            return nil
        }

        var suggestions: [EntityDedupeSuggestion] = []
        for idx in candidateIDs.indices {
            guard let entry = rawByIndex[idx],
                  let suggestion = resolveDedupeSuggestion(
                      index: idx,
                      entry: entry,
                      rawByIndex: rawByIndex,
                      candidateIDs: candidateIDs,
                      existingIDs: existingIDs
                  ) else {
                continue
            }
            suggestions.append(suggestion)
        }
        return suggestions
    }

    private static func resolveDedupeSuggestion(
        index idx: Int,
        entry: (dupExisting: Int, mergeNew: Int, canonical: String, aliases: [String]),
        rawByIndex: [Int: (dupExisting: Int, mergeNew: Int, canonical: String, aliases: [String])],
        candidateIDs: [String],
        existingIDs: [String]
    ) -> EntityDedupeSuggestion? {
        let sourceID = candidateIDs[idx]
        if entry.dupExisting >= 0 {
            let targetID = existingIDs[entry.dupExisting]
            guard sourceID != targetID else { return nil }
            return EntityDedupeSuggestion(
                sourceID: sourceID,
                targetID: targetID,
                canonicalName: "",
                extraAliases: entry.aliases
            )
        }
        guard entry.mergeNew >= 0 else { return nil }

        let (resolvedExistingTarget, rootCandidateIndex) = traceMergeChain(
            start: entry.mergeNew,
            origin: idx,
            rawByIndex: rawByIndex,
            existingIDs: existingIDs
        )
        let targetID = resolvedExistingTarget ?? candidateIDs[rootCandidateIndex]
        guard sourceID != targetID else { return nil }
        return EntityDedupeSuggestion(
            sourceID: sourceID,
            targetID: targetID,
            canonicalName: resolvedExistingTarget == nil ? entry.canonical : "",
            extraAliases: entry.aliases
        )
    }

    /// 沿着候选内部合并链向上追溯最终目标（支持多跳或指向已并入已有档案的候选），防止环路。
    private static func traceMergeChain(
        start: Int,
        origin: Int,
        rawByIndex: [Int: (dupExisting: Int, mergeNew: Int, canonical: String, aliases: [String])],
        existingIDs: [String]
    ) -> (existingTarget: String?, rootCandidateIndex: Int) {
        var cursor = start
        var visited: Set<Int> = [origin]
        while visited.insert(cursor).inserted, let parent = rawByIndex[cursor] {
            if parent.dupExisting >= 0 {
                return (existingIDs[parent.dupExisting], cursor)
            }
            guard parent.mergeNew >= 0 else { break }
            cursor = parent.mergeNew
        }
        return (nil, cursor)
    }

    static func mergeEntityPage(
        into target: EntityPage,
        from source: EntityPage,
        preferredName: String? = nil,
        extraAliases: [String] = [],
        now: Date = Date()
    ) -> EntityPage {
        var merged = target
        if let preferred = preferredName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferred.isEmpty,
           !isGenericRoleTerm(preferred),
           normalizeName(preferred) != normalizeName(target.name) {
            merged.name = preferred
        }

        let extraNames = [target.name, source.name].filter {
            normalizeName($0) != normalizeName(merged.name)
        }
        merged.aliases = sanitizedAliases(
            target.aliases + source.aliases + extraNames + extraAliases,
            canonicalName: merged.name
        )
        merged.triggerKeywords = deduplicatedNonEmptyStrings(
            target.triggerKeywords + source.triggerKeywords
        )
        if merged.kind == .lore, source.activationMode == .always {
            merged.activationMode = .always
        }
        merged.identity = appendUniqueSentences(target.identity, source.identity)
        merged.summary = appendUniqueSentences(target.summary, source.summary)
        if merged.kind == .character {
            merged.voiceProfile = appendUniqueSentences(target.voiceProfile, source.voiceProfile)
        }
        merged.hardBoundaries = deduplicatedNonEmptyStrings(
            target.hardBoundaries + source.hardBoundaries
        )
        merged.conflictWarnings = deduplicatedNonEmptyStrings(
            target.conflictWarnings + source.conflictWarnings
        )
        merged.currentFactIDs = deduplicatedNonEmptyStrings(
            target.currentFactIDs + source.currentFactIDs
        )
        merged.enabled = target.enabled || source.enabled
        merged.updatedAt = max(target.updatedAt, max(source.updatedAt, now))
        return merged
    }

    // MARK: - 内部辅助
    private static func formatPageLine(_ page: EntityPage) -> String {
        let aliasText = page.aliases.isEmpty ? "" : "（别名：\(page.aliases.joined(separator: "、"))）"
        let anchorSource = !page.identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? page.identity
            : page.summary
        let cleanAnchor = anchorSource
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: "；")
        let clippedAnchor = cleanAnchor.count > 80 ? String(cleanAnchor.prefix(80)) + "…" : cleanAnchor
        return clippedAnchor.isEmpty
            ? "\(page.name)\(aliasText)"
            : "\(page.name)\(aliasText)：\(clippedAnchor)"
    }
}
