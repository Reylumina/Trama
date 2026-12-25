import CoreTextKit
import Foundation

/// 实体名称归一化、泛称过滤、相似度排序与候选匹配辅助。
extension EntityResolver {

    /// 高频无归属称谓与泛称词表：单独出现时不建独立档案，也不写入实体别名以防跨角色串线。
    public static let genericRoleTerms: Set<String> = [
        // 古风/武侠/宫廷称谓
        "师父", "师傅", "师兄", "师姐", "师弟", "师妹", "师叔", "师伯", "师尊", "掌门",
        "长老", "宗主", "堂主", "护法", "弟子", "掌柜", "掌事", "伙计", "账房", "小二",
        "店小二", "侍卫", "守卫", "护卫", "暗卫", "统领", "副将", "将军", "士兵", "校尉",
        "刺客", "杀手", "盗贼", "贼人", "黑衣人", "蒙面人", "白衣人", "青衣人", "道士",
        "和尚", "尼姑", "书生", "秀才", "大夫", "郎中", "船夫", "车夫", "丫鬟", "奴婢",
        "太监", "公公", "嬷嬷", "管事", "陛下", "殿下", "大人", "老爷", "夫人", "小姐",
        "公子", "姑娘", "少爷", "老者", "老人", "少年", "少女", "男子", "女子", "青年",
        "妇人", "路人", "旁人",
        // 亲属称谓
        "父亲", "母亲", "父皇", "母后", "爸爸", "妈妈", "爹", "娘", "爷爷", "奶奶",
        "外公", "外婆", "叔叔", "阿姨", "姑姑", "舅舅", "伯父", "伯母", "哥哥", "姐姐",
        "弟弟", "妹妹", "大哥", "大姐", "二哥", "二姐", "三哥", "三弟", "小妹", "表哥",
        "表姐", "表弟", "表妹", "堂哥", "堂姐", "堂弟", "堂妹", "丈夫", "妻子", "老公",
        "老婆", "儿子", "女儿", "孙子", "孙女",
        // 现代职场与社会身份
        "老师", "教授", "校长", "班主任", "同学", "同桌", "学长", "学姐", "学弟", "学妹",
        "医生", "护士", "院长", "警官", "警察", "队长", "局长", "科长", "主任", "经理",
        "主管", "秘书", "助理", "司机", "保安", "服务员", "老板", "老板娘", "房东", "律师",
        "法官", "记者", "教练", "船长", "机长",
        // 泛指人群与描述称呼
        "神秘人", "陌生人", "男人", "女人", "男孩", "女孩", "小孩", "孩子", "中年人",
        "中年男子", "中年女子", "年轻男子", "年轻女子", "众人", "大家", "所有人", "来人",
    ]

    /// 描述性修饰前缀 + 通用身份后缀组合（如「白衣少年」「年轻警官」「灰衣老者」）。
    private static let genericDescriptiveSuffixes: [String] = [
        "男子", "女子", "男人", "女人", "少年", "少女", "老者", "老人", "老头", "大叔",
        "大妈", "妇人", "青年", "黑衣人", "蒙面人", "侍卫", "护卫", "守卫", "士兵",
        "路人", "刺客", "杀手", "警官", "警察", "医生", "护士", "老师", "服务员", "保安",
        "司机", "老板", "掌柜", "小二", "伙计", "弟子", "长老", "丫鬟", "太监", "和尚", "道士",
    ]

    private static let genericDescriptivePrefixes: [String] = [
        "黑衣", "白衣", "青衣", "红衣", "灰衣", "蓝衣", "紫衣", "锦衣", "布衣", "蒙面",
        "年轻", "中年", "年迈", "老迈", "陌生", "神秘", "高大", "瘦削", "矮胖", "持剑",
        "佩刀", "带刀", "领头", "为首", "守门", "巡逻", "值守", "对面", "身旁", "角落",
        "穿黑衣的", "穿白衣的", "戴面具的", "蒙着面的",
    ]

    private static let pronounTerms: Set<String> = [
        "他", "她", "它", "我", "你", "您", "他们", "她们", "它们", "我们", "你们", "众人",
        "这人", "那人", "此人", "对方", "来者",
    ]

    private static let singleCharTitleTerms: Set<String> = [
        "哥", "姐", "弟", "妹", "叔", "姨", "伯", "爷", "奶", "爹", "娘", "总", "老", "小",
    ]

    /// 名称归一化：去首尾与内部全部空白、统一小写并折叠常见全半角符号。
    public static func normalizeName(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text.lowercased() {
            if ch.isWhitespace || ch == "\u{3000}" { continue }
            switch ch {
            case "（": out.append("(")
            case "）": out.append(")")
            case "－", "—", "–": out.append("-")
            default: out.append(ch)
            }
        }
        return out
    }

    public static func isGenericRoleTerm(_ text: String) -> Bool {
        let key = normalizeName(text)
        guard !key.isEmpty else { return true }
        if genericRoleTerms.contains(key) || pronounTerms.contains(key) || singleCharTitleTerms.contains(key) {
            return true
        }
        if key.count <= 8 {
            for prefix in genericDescriptivePrefixes where key.hasPrefix(prefix) {
                let tail = String(key.dropFirst(prefix.count))
                if genericDescriptiveSuffixes.contains(tail) || genericRoleTerms.contains(tail) {
                    return true
                }
            }
        }
        return false
    }

    /// 从模型输出的引用字段中规范提取请求级短编号（支持 `"E1"`、`"[E1]"`、`"E1（林清羽）"`、`"EV2"` 等）。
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
        let incomingKey = normalizeName(incomingName)
        guard !incomingKey.isEmpty else { return true }
        if isGenericRoleTerm(incomingName) {
            return true
        }
        let existingNameKey = normalizeName(existing.name)
        if incomingKey == existingNameKey {
            return true
        }
        for alias in existing.aliases where !isGenericRoleTerm(alias) {
            if normalizeName(alias) == incomingKey {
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
                .sorted { lhs, rhs in
                    let lhsMentioned = isEntityMentioned(lhs, in: scanText)
                    let rhsMentioned = isEntityMentioned(rhs, in: scanText)
                    if lhsMentioned != rhsMentioned { return lhsMentioned && !rhsMentioned }
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    return lhs.id < rhs.id
                }
                .prefix(cap)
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

    /// 过滤空串、主名本身与无归属泛称，并按归一化键保序去重。
    public static func sanitizedAliases(_ aliases: [String], canonicalName: String) -> [String] {
        let canonicalKey = normalizeName(canonicalName)
        var seen: Set<String> = canonicalKey.isEmpty ? [] : [canonicalKey]
        var result: [String] = []
        for raw in aliases {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = normalizeName(trimmed)
            guard !key.isEmpty,
                  !isGenericRoleTerm(trimmed),
                  seen.insert(key).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    public static func deduplicatedNonEmptyStrings(_ items: [String]) -> [String] {
        NarrativeTextUtilities.deduplicatedNonEmptyStrings(items)
    }

    // MARK: - 句级去重追加

    public static func appendUniqueSentences(
        _ existing: String,
        _ incoming: String,
        separator: String = "\n"
    ) -> String {
        NarrativeTextUtilities.appendUniqueSentences(existing, incoming, separator: separator)
    }

    private static func comparisonKey(_ text: String) -> String {
        NarrativeTextUtilities.comparisonKey(text)
    }

    public static func splitSentences(_ text: String) -> [String] {
        NarrativeTextUtilities.splitSentences(text)
    }

    public static func trimToSentenceBoundary(_ text: String, maxLength: Int) -> String {
        NarrativeTextUtilities.trimToSentenceBoundary(text, maxLength: maxLength)
    }

    public static func deduplicateCrossFieldText(
        primary: String,
        referenceTexts: [String]
    ) -> String {
        NarrativeTextUtilities.deduplicateCrossFieldText(
            primary: primary,
            referenceTexts: referenceTexts
        )
    }

    /// 判断实体档案是否存在句内重复或跨字段（identity / summary / voiceProfile）重复句。
    public static func hasDuplicateSentencesAcrossFields(in page: EntityPage) -> Bool {
        var seen = Set<String>()
        let fields = [page.identity, page.summary, page.voiceProfile]
        for field in fields {
            for sentence in splitSentences(field) {
                let key = comparisonKey(sentence)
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
                .flatMap { Array(normalizeName($0)) }
        )
        let candidateProfileChars = Set(
            candidates.flatMap { [$0.identity, $0.summary] }
                .flatMap { Array(comparisonKey($0)) }
        )
        return existing
            .sorted { lhs, rhs in
                let lhsNameOverlap = Set(normalizeName(lhs.name)).intersection(candidateNameChars).count
                let rhsNameOverlap = Set(normalizeName(rhs.name)).intersection(candidateNameChars).count
                let lhsProfileOverlap = Set(comparisonKey(lhs.identity)).intersection(candidateProfileChars).count
                let rhsProfileOverlap = Set(comparisonKey(rhs.identity)).intersection(candidateProfileChars).count
                let lhsScore = lhsNameOverlap * 3 + min(lhsProfileOverlap, 8)
                let rhsScore = rhsNameOverlap * 3 + min(rhsProfileOverlap, 8)
                if lhsScore != rhsScore { return lhsScore > rhsScore }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id < rhs.id
            }
            .prefix(limit)
            .map { $0 }
    }
}
