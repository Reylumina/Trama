import CoreModelKit
import CoreTextKit
import Foundation

/// 实体解析、短序号映射、泛称过滤、句级追加与候选去重的纯本地确定性辅助工具。
public enum EntityResolver {

    // MARK: - 请求级 Short-ID 映射

    public struct ShortIDBiMap: Hashable {
        private(set) var shortToReal: [String: String] = [:]
        private(set) var realToShort: [String: String] = [:]

        public init(prefix: String, ids: [String] = []) {
            for (index, id) in ids.enumerated() where !id.isEmpty {
                let short = "\(prefix)\(index + 1)"
                shortToReal[short] = id
                realToShort[id] = short
            }
        }

        public var isEmpty: Bool { shortToReal.isEmpty }
        public var count: Int { shortToReal.count }

        public func realID(for shortToken: String) -> String? {
            shortToReal[shortToken]
        }

        public func shortID(for realID: String) -> String? {
            realToShort[realID]
        }
    }

    public struct ExtractionIDMapping: Hashable {
        public var entities: ShortIDBiMap
        public var events: ShortIDBiMap
        public var threads: ShortIDBiMap
        public var facts: ShortIDBiMap
        public var beliefs: ShortIDBiMap

        public init(
            entities: ShortIDBiMap = ShortIDBiMap(prefix: "E"),
            events: ShortIDBiMap = ShortIDBiMap(prefix: "EV"),
            threads: ShortIDBiMap = ShortIDBiMap(prefix: "T"),
            facts: ShortIDBiMap = ShortIDBiMap(prefix: "F"),
            beliefs: ShortIDBiMap = ShortIDBiMap(prefix: "B")
        ) {
            self.entities = entities
            self.events = events
            self.threads = threads
            self.facts = facts
            self.beliefs = beliefs
        }

        public var isEmpty: Bool {
            entities.isEmpty
                && events.isEmpty
                && threads.isEmpty
                && facts.isEmpty
                && beliefs.isEmpty
        }

        public static func build(
            entities: [EntityPage],
            events: [EpisodicEvent] = [],
            threads: [ProspectiveThread] = [],
            facts: [WorldFactEvent] = [],
            beliefs: [EpistemicBelief] = []
        ) -> ExtractionIDMapping {
            return ExtractionIDMapping(
                entities: ShortIDBiMap(prefix: "E", ids: entities.map(\.id)),
                events: ShortIDBiMap(prefix: "EV", ids: events.map(\.id)),
                threads: ShortIDBiMap(prefix: "T", ids: threads.map(\.id)),
                facts: ShortIDBiMap(prefix: "F", ids: facts.map(\.id)),
                beliefs: ShortIDBiMap(prefix: "B", ids: beliefs.map(\.id))
            )
        }
    }

    // MARK: - 歧义感知实体查找表

    public enum EntityLookupResult: Equatable {
        case matched(EntityPage)
        case ambiguous([EntityPage])
        case notFound
    }

    public struct EntityLookupIndex {
        private(set) var byID: [String: EntityPage] = [:]
        private var byNormalizedName: [EntityKind: [String: [EntityPage]]] = [:]
        private var byNormalizedAlias: [EntityKind: [String: [EntityPage]]] = [:]
        private var globalByNormalizedName: [String: [EntityPage]] = [:]
        private var globalByNormalizedAlias: [String: [EntityPage]] = [:]

        public init(pages: [EntityPage]) {
            for page in pages {
                register(page)
            }
        }

        public mutating func register(_ page: EntityPage) {
            guard !page.id.isEmpty else { return }
            if let old = byID[page.id] {
                removeFromBuckets(old)
            }
            byID[page.id] = page

            let nameKey = NarrativeTextUtilities.normalizeName(page.name)
            if !nameKey.isEmpty {
                Self.appendUnique(page, into: &byNormalizedName[page.kind, default: [:]][nameKey, default: []])
                Self.appendUnique(page, into: &globalByNormalizedName[nameKey, default: []])
            }
            for alias in page.aliases {
                let aliasKey = NarrativeTextUtilities.normalizeName(alias)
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
            // 1. 请求级短编号（如 E1 / [E1] / E1（林清羽））：需交叉校验类型与姓名兼容性。
            if let shortToken = EntityResolver.parseShortIDToken(cleanID, prefix: "E"),
               let realID = mapping?.entities.realID(for: shortToken),
               let mapped = byID[realID],
               isCompatible(mapped, expectedKind: expectedKind, cleanName: cleanName) {
                return mapped
            }

            // 2. 本轮新建实体引用（如 NEW:林清寒）
            if cleanID.lowercased().hasPrefix("new:") {
                let refKey = NarrativeTextUtilities.normalizeName(String(cleanID.dropFirst(4)))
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

        public func resolve(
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
            let nameKey = NarrativeTextUtilities.normalizeName(effectiveName)

            if !nameKey.isEmpty,
               let created = newEntityRefs[nameKey],
               expectedKind == nil || created.kind == expectedKind {
                return .matched(created)
            }

            if let expectedKind {
                return resolveWithExpectedKind(
                    expectedKind: expectedKind,
                    effectiveName: effectiveName,
                    nameKey: nameKey,
                    aliases: aliases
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
            nameKey: String,
            aliases: [String]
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
            // 仅当入参别名非泛称且在同类别下唯一命中已有正名或别名时，才允许反向归并。
            var candidateByID: [String: EntityPage] = [:]
            for rawAlias in aliases where !EntityResolver.isGenericRoleTerm(rawAlias) {
                let aliasKey = NarrativeTextUtilities.normalizeName(rawAlias)
                guard !aliasKey.isEmpty else { continue }
                if let nameHits = byNormalizedName[expectedKind]?[aliasKey], nameHits.count == 1 {
                    candidateByID[nameHits[0].id] = nameHits[0]
                } else if let aliasHits = byNormalizedAlias[expectedKind]?[aliasKey], aliasHits.count == 1 {
                    candidateByID[aliasHits[0].id] = aliasHits[0]
                }
            }
            if candidateByID.count == 1, let only = candidateByID.values.first {
                return .matched(only)
            }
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
            let nameKey = NarrativeTextUtilities.normalizeName(page.name)
            if !nameKey.isEmpty {
                byNormalizedName[page.kind]?[nameKey]?.removeAll { $0.id == page.id }
                globalByNormalizedName[nameKey]?.removeAll { $0.id == page.id }
            }
            for alias in page.aliases {
                let aliasKey = NarrativeTextUtilities.normalizeName(alias)
                guard !aliasKey.isEmpty else { continue }
                byNormalizedAlias[page.kind]?[aliasKey]?.removeAll { $0.id == page.id }
                globalByNormalizedAlias[aliasKey]?.removeAll { $0.id == page.id }
            }
        }
    }

    // MARK: - 按分类隔离的候选实体去重与合并

    public struct EntityDedupeSuggestion: Equatable {
        public var sourceID: String
        public var targetID: String
        public var canonicalName: String
        public var extraAliases: [String]
    }

    private enum DedupeTarget: Equatable {
        case existing(Int)
        case candidate(Int)
        case none

        init(duplicateCandidateID: Int, mergeWithNewID: Int) {
            if duplicateCandidateID >= 0 {
                self = .existing(duplicateCandidateID)
            } else if mergeWithNewID >= 0 {
                self = .candidate(mergeWithNewID)
            } else {
                self = .none
            }
        }
    }

    private struct DedupeEntry {
        let target: DedupeTarget
        let canonicalName: String
        let aliases: [String]
    }

    public static func buildDedupeMessages(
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
        核对同分类下「本轮新增候选」之间，以及候选与「已有档案」之间是否指代同一对象或同一人物。

        【输出格式】
        仅输出单个合法 JSON 对象，字段与下方模板完全一致，省略解释文字：
        {"resolutions":[{"id":0,"duplicate_candidate_id":-1,"merge_with_new_id":-1,"canonical_name":"","aliases":[]}]}

        【约束】
        1. 每个候选 `id`（0 至 \(sameKindCandidates.count - 1)）最多出现一次。
        2. 仅当确认为同一实体（本名、别称、简称或头衔变体且身份描述兼容）时才合并；名称相似但实为不同个体或存疑时，保持 `duplicate_candidate_id: -1` 与 `merge_with_new_id: -1`。
        3. 命中「已有档案」时，将对应 `candidate_id` 填入 `duplicate_candidate_id`，保持 `merge_with_new_id: -1` 并保留已有档案原名。
        4. 未命中「已有档案」但与更小序号的本轮候选为同一实体时，保持 `duplicate_candidate_id: -1`，并将该更小序号 `id` 填入 `merge_with_new_id`。
        5. 合并依据仅限专名与可唯一对应的别称，跳过师父、黑衣人、掌柜、哥哥、医生、警官等无归属泛称与称谓。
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

    public static func parseDedupeResponse(
        from raw: String,
        candidateIDs: [String],
        existingIDs: [String]
    ) -> [EntityDedupeSuggestion]? {
        guard !candidateIDs.isEmpty,
              let dto = try? ExtractionSchema.decode(ExtractionSchema.DedupeResponseDTO.self, from: raw),
              let list = dto.resolutions else {
            return nil
        }

        var rawByIndex: [Int: DedupeEntry] = [:]
        for item in list {
            guard let id = item.id,
                  candidateIDs.indices.contains(id),
                  rawByIndex[id] == nil else {
                continue
            }
            // 单条索引越界时跳过该项，避免因局部格式瑕疵整批丢弃有效去重结果。
            guard let target = validatedDedupeTarget(
                for: item,
                sourceIndex: id,
                candidateIDs: candidateIDs,
                existingIDs: existingIDs
            ) else {
                continue
            }
            rawByIndex[id] = DedupeEntry(
                target: target,
                canonicalName: item.canonicalName,
                aliases: item.aliases
            )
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
        entry: DedupeEntry,
        rawByIndex: [Int: DedupeEntry],
        candidateIDs: [String],
        existingIDs: [String]
    ) -> EntityDedupeSuggestion? {
        let sourceID = candidateIDs[idx]
        switch entry.target {
        case .existing(let existingIndex):
            let targetID = existingIDs[existingIndex]
            guard sourceID != targetID else { return nil }
            return EntityDedupeSuggestion(
                sourceID: sourceID,
                targetID: targetID,
                canonicalName: "",
                extraAliases: entry.aliases
            )
        case .candidate(let candidateIndex):
            let (resolvedExistingTarget, rootCandidateIndex) = traceMergeChain(
                start: candidateIndex,
                origin: idx,
                rawByIndex: rawByIndex,
                existingIDs: existingIDs
            )
            let targetID = resolvedExistingTarget ?? candidateIDs[rootCandidateIndex]
            guard sourceID != targetID else { return nil }
            return EntityDedupeSuggestion(
                sourceID: sourceID,
                targetID: targetID,
                canonicalName: resolvedExistingTarget == nil ? entry.canonicalName : "",
                extraAliases: entry.aliases
            )
        case .none:
            return nil
        }
    }

    private static func validatedDedupeTarget(
        for item: ExtractionSchema.DedupeResolutionDTO,
        sourceIndex: Int,
        candidateIDs: [String],
        existingIDs: [String]
    ) -> DedupeTarget? {
        let duplicateIndex = item.duplicateCandidateID
        let mergeIndex = item.mergeWithNewID
        if duplicateIndex >= 0, !existingIDs.indices.contains(duplicateIndex) {
            return nil
        }
        if mergeIndex >= 0,
           (!candidateIDs.indices.contains(mergeIndex) || mergeIndex == sourceIndex) {
            return nil
        }
        return DedupeTarget(
            duplicateCandidateID: duplicateIndex,
            mergeWithNewID: mergeIndex
        )
    }

    /// 沿着候选内部合并链向上追溯最终目标（支持多跳或指向已并入已有档案的候选），防止环路。
    private static func traceMergeChain(
        start: Int,
        origin: Int,
        rawByIndex: [Int: DedupeEntry],
        existingIDs: [String]
    ) -> (existingTarget: String?, rootCandidateIndex: Int) {
        var cursor = start
        var visited: Set<Int> = [origin]
        while visited.insert(cursor).inserted, let parent = rawByIndex[cursor] {
            switch parent.target {
            case .existing(let existingIndex):
                return (existingIDs[existingIndex], cursor)
            case .candidate(let next):
                cursor = next
            case .none:
                return (nil, cursor)
            }
        }
        return (nil, cursor)
    }

    public static func mergeEntityPage(
        into target: EntityPage,
        from source: EntityPage,
        preferredName: String? = nil,
        extraAliases: [String] = [],
        now: Date = Date()
    ) -> EntityPage {
        target.merged(
            with: source,
            preferredName: preferredName,
            extraAliases: extraAliases,
            now: now,
            aliasSanitizer: { aliases, canonicalName in
                sanitizedAliases(aliases, canonicalName: canonicalName)
            }
        )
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
