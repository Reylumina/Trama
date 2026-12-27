import CoreTextKit
import Foundation

/// 实体名称归一化、泛称过滤、相似度排序与候选匹配辅助。
extension EntityResolver {

    public static let genericRoleTerms: Set<String> = NarrativeAliasRules.genericRoleTerms

    public static func isGenericRoleTerm(_ text: String) -> Bool {
        NarrativeAliasRules.isGenericRoleTerm(text)
    }

    /// 从模型输出的引用字段中提取请求级短编号（支持 `"E1"`、`"[E1]"`、`"E1（林清羽）"`、`"EV2"` 等）。
    public static func parseShortIDToken(_ raw: String, prefix: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let stripped = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "[]【】()（）\"' "))
        let upper = stripped.uppercased()
        let upperPrefix = prefix.uppercased()
        guard upper.hasPrefix(upperPrefix) else { return nil }
        let afterPrefix = upper.dropFirst(upperPrefix.count)
        let digits = afterPrefix.prefix { $0.isASCII && $0.isNumber }
        // 去掉前导零（如 E01 -> E1）以便命中短编号表。
        guard let num = Int(digits), num > 0 else { return nil }
        let remainder = afterPrefix.dropFirst(digits.count)
        if let next = remainder.first, !shortIDSeparators.contains(next) {
            return nil
        }
        return "\(upperPrefix)\(num)"
    }

    private static let shortIDSeparators: Set<Character> = [
        " ", "\t", "(", "（", ":", "：", "|", "｜", "-", "—", "]", "】", ")", "）",
    ]

    /// 校验抽取项的 `name` 是否与已有实体兼容，防止模型把短编号 `E1` 标错给另一个人物导致别名污染。
    public static func isNameCompatible(_ incomingName: String, with existing: EntityPage) -> Bool {
        let incomingKey = NarrativeText.normalizeName(incomingName)
        guard !incomingKey.isEmpty else { return true }
        if isGenericRoleTerm(incomingName) {
            return true
        }
        let existingNameKey = NarrativeText.normalizeName(existing.name)
        if incomingKey == existingNameKey {
            return true
        }
        for alias in existing.aliases where !isGenericRoleTerm(alias) {
            if NarrativeText.normalizeName(alias) == incomingKey {
                return true
            }
        }
        return false
    }

    /// 按分类独立配额挑选已知实体注入提示词，防止人物被地点/物件/世界观挤出视野。
    public static func prioritizeEntitiesByKindQuota(
        _ pages: [EntityPage],
        in scanText: String,
        targetKind: EntityKind? = nil,
        quotas: [EntityKind: Int] = NarrativeConfig.EntityPromptQuota.byKind
    ) -> [EntityPage] {
        guard !pages.isEmpty else { return [] }
        let orderedKinds: [EntityKind]
        if let targetKind {
            orderedKinds = [targetKind]
        } else {
            orderedKinds = EntityKind.allCases
        }

        var selected: [EntityPage] = []
        for kind in orderedKinds {
            let cap = targetKind != nil
                ? max(quotas[kind] ?? NarrativeConfig.EntityPromptQuota.focusedKindMinimum, NarrativeConfig.EntityPromptQuota.focusedKindMinimum)
                : (quotas[kind] ?? 10)
            guard cap > 0 else { continue }
            let bucket = pages
                .filter { $0.kind == kind }
                .map { page in (page: page, mentioned: isEntityMentioned(page, in: scanText)) }
                .sorted { lhs, rhs in
                    if lhs.mentioned != rhs.mentioned { return lhs.mentioned && !rhs.mentioned }
                    if lhs.page.updatedAt != rhs.page.updatedAt { return lhs.page.updatedAt > rhs.page.updatedAt }
                    return lhs.page.id < rhs.page.id
                }
                .prefix(cap)
                .map(\.page)
            selected.append(contentsOf: bucket)
        }
        return selected
    }

    public static func isEntityMentioned(_ page: EntityPage, in scanText: String) -> Bool {
        guard !scanText.isEmpty else { return false }
        let name = page.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, scanText.localizedCaseInsensitiveContains(name) {
            return true
        }
        return page.aliases.contains { alias in
            let clean = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.count >= 2
                && !isGenericRoleTerm(clean)
                && scanText.localizedCaseInsensitiveContains(clean)
        }
    }

    public static func sanitizedAliases(_ aliases: [String], canonicalName: String) -> [String] {
        NarrativeAliasRules.sanitizedAliases(aliases, canonicalName: canonicalName)
    }

    /// 判断实体档案是否存在句内重复或跨字段（identity / summary / voiceProfile）重复句。
    public static func hasDuplicateSentencesAcrossFields(in page: EntityPage) -> Bool {
        var seen = Set<String>()
        let fields = [page.identity, page.summary, page.voiceProfile]
        for field in fields {
            for sentence in NarrativeText.splitSentences(field) {
                let key = NarrativeText.comparisonKey(sentence)
                guard !key.isEmpty else { continue }
                if !seen.insert(key).inserted {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - 相似度排序辅助

    public static func prioritizeExistingForDedupe(
        _ existing: [EntityPage],
        against candidates: [EntityPage],
        limit: Int
    ) -> [EntityPage] {
        guard existing.count > limit else {
            return existing.sorted { $0.updatedAt > $1.updatedAt }
        }
        let candidateNameChars = Set(
            candidates.flatMap { [$0.name] + $0.aliases }
                .flatMap { Array(NarrativeText.normalizeName($0)) }
        )
        let candidateProfileChars = Set(
            candidates.flatMap { [$0.identity, $0.summary] }
                .flatMap { Array(NarrativeText.comparisonKey($0)) }
        )
        return existing
            .map { page -> (page: EntityPage, score: Int) in
                let nameOverlap = Set(NarrativeText.normalizeName(page.name))
                    .intersection(candidateNameChars).count
                let profileOverlap = Set(NarrativeText.comparisonKey(page.identity))
                    .intersection(candidateProfileChars).count
                return (page: page, score: nameOverlap * 3 + min(profileOverlap, 8))
            }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.page.updatedAt != rhs.page.updatedAt { return lhs.page.updatedAt > rhs.page.updatedAt }
                return lhs.page.id < rhs.page.id
            }
            .prefix(limit)
            .map(\.page)
    }
}
