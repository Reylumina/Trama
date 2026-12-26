import CoreContextKit
import CoreLLMKit
import CoreModelKit
import Foundation
import CoreTextKit

/// 只读叙事工具执行所需的本地上下文，全部检索严格限定于当前写作锚点之前的已确立内容。
public struct NarrativeToolContext {
    public var pages: [String]
    public var causalLimit: Int?
    public var materializedState: NarrativeSnapshot
    public var losslessHistory: [LLMMessage]
    public var bm25Index: ManuscriptIndex.IncrementalBM25Index?
    public var povCharacterID: String?

    public init(
        pages: [String] = [],
        causalLimit: Int? = nil,
        materializedState: NarrativeSnapshot,
        losslessHistory: [LLMMessage] = [],
        bm25Index: ManuscriptIndex.IncrementalBM25Index? = nil,
        povCharacterID: String? = nil
    ) {
        self.pages = pages
        self.causalLimit = causalLimit
        self.materializedState = materializedState
        self.losslessHistory = losslessHistory
        self.bm25Index = bm25Index
        self.povCharacterID = povCharacterID
    }
}

public struct NarrativeToolExecution: Equatable, Sendable {
    public var callID: String
    public var toolName: String
    public var output: String

    public init(callID: String, toolName: String, output: String) {
        self.callID = callID
        self.toolName = toolName
        self.output = output
    }
}

/// 固定只读回查工具契约与本地执行器：工具列表保持静态以利前缀缓存，
/// 不支持工具调用的网关则自动跳过工具声明并在本地完成预补检。
public enum NarrativeReadTools {

    public static let maxStepsPerTurn = 2

    public static let grepManuscriptName = "grep_manuscript"
    public static let readEntityPageName = "read_entity_page"
    public static let restoreTurnName = "restore_turn"

    public static let definitions: [LLMToolDefinition] = [
        LLMToolDefinition(
            name: grepManuscriptName,
            description: "在已写正文中检索远期确切措辞（非正则模式自动展开同实体别名并支持空格多词共现，超限时按全书进度分桶抽样并回显页段分布），自动截断当前续写锚点之后的未发生剧情。",
            parametersJSON: """
            {"type":"object","properties":{"pattern":{"type":"string","description":"检索关键词、空格分隔多词共现或正则表达式"},"context_lines":{"type":"integer","description":"前后保留行数，默认 1"},"regex":{"type":"boolean","description":"是否作为正则表达式匹配"}},"required":["pattern"]}
            """
        ),
        LLMToolDefinition(
            name: readEntityPageName,
            description: "按 ID、名称或别名读取离场人物、地点、物件或世界观的完整档案与关联事实。",
            parametersJSON: """
            {"type":"object","properties":{"entity_id":{"type":"string","description":"实体 ID、姓名或别名"},"section":{"type":"string","description":"可选节标题筛选，如：声音档案、行为底线、核心规则与例外、当前事实"}},"required":["entity_id"]}
            """
        ),
        LLMToolDefinition(
            name: restoreTurnName,
            description: "恢复已被历史折叠的早期对话步骤原文，仅当需要核对早期具体指示或废弃草稿时调用。",
            parametersJSON: """
            {"type":"object","properties":{"step_range":{"type":"string","description":"步骤序号或区间，例如 2 或 1-3"}},"required":["step_range"]}
            """
        ),
    ]

    /// 判断当前服务商是否宜默认开启原生只读工具声明；不支持或已降级的通道返回 false。
    public static func supportsNativeTools(provider: ProviderSetting?) -> Bool {
        guard let provider else { return false }
        return !provider.disablesNativeTools
    }

    public static func execute(
        call: LLMToolCall,
        context: NarrativeToolContext
    ) -> NarrativeToolExecution {
        let args = parseArguments(call.arguments)
        let output: String

        switch call.functionName {
        case grepManuscriptName:
            let pattern = argumentString(args, keys: ["pattern", "query", "keyword"])
            let contextLines = argumentInt(args, keys: ["context_lines"]) ?? 1
            let regex = argumentBool(args, key: "regex") ?? false
            output = executeGrep(
                pattern: pattern,
                contextLines: contextLines,
                regex: regex,
                context: context
            )
        case readEntityPageName:
            let entityKey = argumentString(args, keys: ["entity_id", "name", "entity_name", "query"])
            let section = args?["section"]?.stringValue
            let povFilter = POVBlindSpotFilter(
                povCharacterID: context.povCharacterID,
                state: context.materializedState
            )
            output = executeReadEntity(
                entityKey: entityKey,
                section: section,
                state: context.materializedState,
                povFilter: povFilter
            )
        case restoreTurnName:
            let stepRange = argumentString(args, keys: ["step_range", "range", "turn"])
            output = ReFoldManager.restoreTurns(
                stepRange: stepRange,
                from: context.losslessHistory
            )
        default:
            output = "未知只读工具：\(call.functionName)"
        }

        return NarrativeToolExecution(
            callID: call.id,
            toolName: call.functionName,
            output: boundedOutput(output, maxChars: 2_600)
        )
    }

    private static func executeGrep(
        pattern: String,
        contextLines: Int,
        regex: Bool,
        context: NarrativeToolContext
    ) -> String {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "检索关键词不能为空。"
        }
        let aliasGroups: [[String]] = regex ? [] : context.materializedState.entityPages.values
            .filter { $0.enabled && !$0.aliases.isEmpty }
            .map { [$0.name] + $0.aliases }
        let povFilter = POVBlindSpotFilter(
            povCharacterID: context.povCharacterID,
            state: context.materializedState
        )
        let result = ManuscriptIndex.grepManuscriptDetailed(
            pages: context.pages,
            pattern: trimmed,
            contextLines: min(3, max(0, contextLines)),
            regex: regex,
            causalLimit: context.causalLimit,
            maxMatches: 8,
            aliasGroups: aliasGroups,
            isExcluded: { hit in
                povFilter.masks(text: hit.contextSnippet) || povFilter.masks(text: hit.matchedText)
            }
        )
        if let regexError = result.regexError {
            return "正则表达式「\(trimmed)」语法无效（\(regexError)）。请修正正则表达式，或将 regex 设为 false 后改用关键词检索。"
        }
        if !result.matches.isEmpty {
            let distSuffix = result.pageDistributionSummary.isEmpty
                ? ""
                : "（页段分布：\(result.pageDistributionSummary)）"
            let header = result.totalMatchCount > result.matches.count
                ? "共命中 \(result.totalMatchCount) 处（按全书进度分桶展示 \(result.matches.count) 处）\(distSuffix)："
                : "共命中 \(result.totalMatchCount) 处\(distSuffix)："
            let formattedEntries = result.matches.enumerated().map { idx, hit in
                "[\(idx + 1)] 第 \(hit.pageIndex + 1) 页 第 \(hit.lineNumber) 行\n\(hit.contextSnippet)"
            }
            let body = joinCompleteBlocks(
                header: header,
                blocks: formattedEntries,
                totalCount: result.totalMatchCount,
                charBudget: 2_320
            )
            return body + "\n（以上为早期原文片段，仅作回忆与措辞参照；若与当前实体近况冲突，以当前状态为准。）"
        }

        if !regex {
            let fallbackExcerpts = recallBM25Fallback(
                query: trimmed,
                context: context
            ).filter { !povFilter.masks(text: $0.text) }
            if !fallbackExcerpts.isEmpty {
                let blocks = fallbackExcerpts.enumerated().map { idx, item in
                    "[BM25相关段落 \(idx + 1)]\n\(item.text)"
                }
                let body = joinCompleteBlocks(
                    header: "字面精确匹配「\(trimmed)」未命中，已自动切换关联段落检索：",
                    blocks: blocks,
                    totalCount: blocks.count,
                    charBudget: 2_320
                )
                return body + "\n（以上为早期原文片段，仅作回忆与措辞参照；若与当前实体近况冲突，以当前状态为准。）"
            }
        }

        return "在当前锚点之前的正文中未找到「\(trimmed)」（建议改用更简短的核心人名、地名或物件名重试）。"
    }

    private static func joinCompleteBlocks(
        header: String,
        blocks: [String],
        totalCount: Int,
        charBudget: Int
    ) -> String {
        guard !blocks.isEmpty else { return header }
        var kept: [String] = []
        var usedChars = header.count + 1
        let separator = "\n---\n"
        for block in blocks {
            let cost = (kept.isEmpty ? 0 : separator.count) + block.count
            if !kept.isEmpty && usedChars + cost > charBudget {
                break
            }
            kept.append(block)
            usedChars += cost
        }
        var output = header + "\n" + kept.joined(separator: separator)
        if kept.count < blocks.count {
            output += "\n（输出预算已满，已完整展示 \(kept.count) 条，全书共命中 \(totalCount) 处；如需缩小范围请使用更具体的关键词。）"
        }
        return output
    }

    private static func recallBM25Fallback(
        query: String,
        context: NarrativeToolContext
    ) -> [ManuscriptIndex.Excerpt] {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "|｜/、，,"))
        let splitTerms = query
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let queryTerms = splitTerms.count > 1 ? splitTerms : [query]
        let domainTerms = context.materializedState.domainTerms()

        // 优先复用已缓存的按页增量 BM25 索引，避免将全书拼回单串并全量重分词。
        if let cachedIndex = context.bm25Index, cachedIndex.cachedPageCount > 0 {
            return cachedIndex.recall(
                queryTerms: queryTerms,
                instructionText: query,
                domainTerms: domainTerms,
                causalLimit: context.causalLimit,
                maxResults: 5,
                maxTokens: 900
            )
        }

        // 未传入缓存索引时，按页构建增量索引并遵守 causalLimit，不拼全书大字符串。
        guard !context.pages.isEmpty else { return [] }
        var tempIndex = ManuscriptIndex.IncrementalBM25Index()
        var offset = 0
        for (pageIdx, page) in context.pages.enumerated() {
            let pageLen = (page as NSString).length
            if let limit = context.causalLimit, offset >= limit { break }
            tempIndex.updatePage(
                index: pageIdx,
                text: page,
                utf16Start: offset,
                domainTerms: domainTerms
            )
            offset += pageLen
        }
        return tempIndex.recall(
            queryTerms: queryTerms,
            instructionText: query,
            domainTerms: domainTerms,
            causalLimit: context.causalLimit,
            maxResults: 5,
            maxTokens: 900
        )
    }

    private static func executeReadEntity(
        entityKey: String,
        section: String?,
        state: NarrativeSnapshot,
        povFilter: POVBlindSpotFilter
    ) -> String {
        let needle = entityKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            return "未提供实体 ID 或名称。"
        }

        if let exactByID = state.entityPages[needle] {
            return renderEntityPage(
                exactByID,
                section: section,
                state: state,
                povFilter: povFilter
            )
        }

        let allPages = sortedEntityPages(in: state)
        let normalizedNeedle = NarrativeTextUtilities.normalizeName(needle)
        let exactNormalizedHits = exactNameMatches(in: allPages, normalizedNeedle: normalizedNeedle)
        if !exactNormalizedHits.isEmpty {
            var combined = exactNormalizedHits
            if normalizedNeedle.count >= 2 {
                let exactIDs = Set(exactNormalizedHits.map(\.id))
                let relatedFuzzy = fuzzyNameMatches(in: allPages, normalizedNeedle: normalizedNeedle)
                    .filter { !exactIDs.contains($0.id) }
                combined.append(contentsOf: relatedFuzzy)
            }
            return renderEntityMatches(
                Array(combined.prefix(3)),
                section: section,
                state: state,
                povFilter: povFilter
            )
        }

        if normalizedNeedle.count >= 2 {
            let fuzzyHits = fuzzyNameMatches(in: allPages, normalizedNeedle: normalizedNeedle)
            if !fuzzyHits.isEmpty {
                return renderFuzzyEntityMatches(
                    fuzzyHits,
                    needle: needle,
                    section: section,
                    state: state,
                    povFilter: povFilter
                )
            }
        }

        let relatedBlocks = searchEventsAndThreads(
            matching: needle,
            state: state,
            povFilter: povFilter
        )
        if !relatedBlocks.isEmpty {
            return "未找到与「\(needle)」直接匹配的实体档案，但在剧情事件与伏笔中检索到关联条目：\n\n"
                + relatedBlocks.joined(separator: "\n\n")
        }
        return renderUnmatchedEntityHint(needle: needle, allPages: allPages)
    }

    private static func sortedEntityPages(in state: NarrativeSnapshot) -> [EntityPage] {
        state.entityPages.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id < rhs.id
        }
    }

    private static func normalizedNames(of page: EntityPage) -> [String] {
        ([page.name] + page.aliases + page.triggerKeywords)
            .map(NarrativeTextUtilities.normalizeName)
    }

    private static func exactNameMatches(
        in pages: [EntityPage],
        normalizedNeedle: String
    ) -> [EntityPage] {
        pages.filter { page in
            normalizedNames(of: page).contains(normalizedNeedle)
        }
    }

    private static func fuzzyNameMatches(
        in pages: [EntityPage],
        normalizedNeedle: String
    ) -> [EntityPage] {
        pages.filter { page in
            normalizedNames(of: page).contains { norm in
                guard norm.count >= 2 else { return false }
                return norm.contains(normalizedNeedle) || normalizedNeedle.contains(norm)
            }
        }
    }

    private static func renderEntityMatches(
        _ pages: [EntityPage],
        section: String?,
        state: NarrativeSnapshot,
        povFilter: POVBlindSpotFilter
    ) -> String {
        pages
            .map { renderEntityPage($0, section: section, state: state, povFilter: povFilter) }
            .joined(separator: "\n\n---\n\n")
    }

    private static func renderFuzzyEntityMatches(
        _ fuzzyHits: [EntityPage],
        needle: String,
        section: String?,
        state: NarrativeSnapshot,
        povFilter: POVBlindSpotFilter
    ) -> String {
        if fuzzyHits.count <= 3 {
            return renderEntityMatches(
                fuzzyHits,
                section: section,
                state: state,
                povFilter: povFilter
            )
        }
        let candidates = fuzzyHits.prefix(10).map {
            "- \($0.name)（\($0.kind.displayName)，ID: \($0.id)）"
        }
        return "「\(needle)」匹配到多个档案，请改用以下更精确的实体 ID 或全名查询：\n"
            + candidates.joined(separator: "\n")
    }

    private static func renderUnmatchedEntityHint(
        needle: String,
        allPages: [EntityPage]
    ) -> String {
        let available = allPages.prefix(12).map {
            "- \($0.name)（\($0.kind.displayName)，ID: \($0.id)）"
        }
        if available.isEmpty {
            return "未找到与「\(needle)」匹配的实体档案页，当前尚未建立任何实体档案。"
        }
        return "未找到与「\(needle)」匹配的实体档案、事件或伏笔。当前可查阅档案示例（共 \(allPages.count) 项）：\n"
            + available.joined(separator: "\n")
    }

    private static func renderEntityPage(
        _ page: EntityPage,
        section: String?,
        state: NarrativeSnapshot,
        povFilter: POVBlindSpotFilter
    ) -> String {
        let visibleEvents = state.events(for: page.id)
            .filter { !povFilter.masks(text: $0.formattedSummaryLine) }
        let sections = structuredEntitySections(
            page: page,
            facts: povFilter.visibleFacts(for: page, in: state),
            beliefs: povFilter.visibleBeliefs(for: page, in: state),
            relatedEvents: visibleEvents
        )
        let cleanSection = section?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !cleanSection.isEmpty else {
            return renderFullEntityPage(page, sections: sections)
        }

        let lowerSection = cleanSection.lowercased()
        if let hit = sections.first(where: {
            $0.title.lowercased().contains(lowerSection)
                || $0.body.lowercased().contains(lowerSection)
        }) {
            return "# \(page.name)\n\n## \(hit.title)\n\(hit.body)"
        }
        return renderFullEntityPage(page, sections: sections)
    }

    private struct StructuredEntitySection {
        let title: String
        let body: String
    }

    private static func structuredEntitySections(
        page: EntityPage,
        facts: [WorldFactEvent],
        beliefs: [EpistemicBelief],
        relatedEvents: [EpisodicEvent]
    ) -> [StructuredEntitySection] {
        var sections: [StructuredEntitySection] = []

        var overview: [String] = []
        let cleanIdentity = page.identity.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSummary = page.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanIdentity.isEmpty { overview.append(cleanIdentity) }
        if !cleanSummary.isEmpty, cleanSummary != cleanIdentity {
            overview.append(cleanSummary)
        }
        if !overview.isEmpty {
            sections.append(StructuredEntitySection(
                title: page.kind.markdownOverviewHeading,
                body: overview.joined(separator: "\n")
            ))
        }

        let cleanVoice = page.voiceProfile.trimmingCharacters(in: .whitespacesAndNewlines)
        if page.kind == .character, !cleanVoice.isEmpty {
            sections.append(StructuredEntitySection(title: "声音档案", body: cleanVoice))
        }

        if !page.hardBoundaries.isEmpty {
            sections.append(StructuredEntitySection(
                title: page.kind.boundariesLabel,
                body: page.hardBoundaries.map { "- \($0)" }.joined(separator: "\n")
            ))
        }

        let ownFacts = facts
            .filter { $0.entityID == page.id && !$0.isRetracted }
            .sorted { lhs, rhs in
                if lhs.attribute != rhs.attribute { return lhs.attribute < rhs.attribute }
                return lhs.id < rhs.id
            }
        if !ownFacts.isEmpty {
            let lines = ownFacts.map { fact -> String in
                if let quote = fact.quoteAnchor?.quote, !quote.isEmpty {
                    return "- `\(fact.attribute)`: \(fact.value)（原文「\(quote)」）"
                }
                return "- `\(fact.attribute)`: \(fact.value)"
            }
            sections.append(StructuredEntitySection(
                title: "当前事实",
                body: lines.joined(separator: "\n")
            ))
        }

        let ownBeliefs = beliefs
            .filter { $0.characterID == page.id }
            .sorted { lhs, rhs in
                if lhs.topic != rhs.topic { return lhs.topic < rhs.topic }
                return lhs.id < rhs.id
            }
        if !ownBeliefs.isEmpty {
            let lines = ownBeliefs.map { belief in
                let secretTag = belief.knowsSecret ? "已掌握" : "尚未知晓/存在盲区"
                return "- [\(secretTag)] \(belief.topic)：\(belief.believedTruth)"
            }
            sections.append(StructuredEntitySection(
                title: "角色认知 B[c]",
                body: lines.joined(separator: "\n")
            ))
        }

        if !page.conflictWarnings.isEmpty {
            let lines = page.conflictWarnings.map { "- [冲突] \($0)" }
            sections.append(StructuredEntitySection(
                title: "待确认冲突",
                body: lines.joined(separator: "\n")
            ))
        }

        if !relatedEvents.isEmpty {
            let lines = relatedEvents.prefix(6).map { "- \($0.formattedSummaryLine)" }
            sections.append(StructuredEntitySection(
                title: "关联关键事件",
                body: lines.joined(separator: "\n")
            ))
        }
        return sections
    }

    private static func renderFullEntityPage(
        _ page: EntityPage,
        sections: [StructuredEntitySection]
    ) -> String {
        var parts: [String] = ["# \(page.name)"]
        var metaLines: [String] = []
        if !page.aliases.isEmpty {
            metaLines.append("- 别名：\(page.aliases.joined(separator: "、"))")
        }
        if page.kind == .lore {
            metaLines.append("- 生效方式：\(page.activationMode.displayName)")
        }
        if !page.triggerKeywords.isEmpty {
            metaLines.append("- 触发词：\(page.triggerKeywords.joined(separator: "、"))")
        }
        if !metaLines.isEmpty {
            parts.append(metaLines.joined(separator: "\n"))
        }
        for section in sections {
            parts.append("## \(section.title)\n\(section.body)")
        }
        return parts.joined(separator: "\n\n")
    }

    private static func searchEventsAndThreads(
        matching needle: String,
        state: NarrativeSnapshot,
        povFilter: POVBlindSpotFilter
    ) -> [String] {
        var sections: [String] = []
        let lowerNeedle = needle.lowercased()
        let eventHits = state.sortedEpisodicEvents().filter { event in
            let combined = [event.title, event.arcTitle, event.scene, event.cause, event.development, event.outcome]
            let matches = combined
                .contains { !$0.isEmpty && $0.lowercased().contains(lowerNeedle) }
            return matches && !povFilter.masks(text: combined.joined(separator: " "))
        }
        if !eventHits.isEmpty {
            let lines = eventHits.prefix(4).map { "- \($0.formattedSummaryLine)" }
            sections.append("【匹配关键事件】\n" + lines.joined(separator: "\n"))
        }

        let threadHits = state.threads.values
            .sorted { $0.updatedAt > $1.updatedAt }
            .filter { thread in
                let matches = thread.goal.lowercased().contains(lowerNeedle)
                    || thread.activationCue.lowercased().contains(lowerNeedle)
                return matches && !povFilter.masks(text: thread.goal + " " + thread.activationCue)
            }
        if !threadHits.isEmpty {
            let lines = threadHits.prefix(4).map {
                let cue = $0.activationCue.isEmpty ? "" : "（线索：\($0.activationCue)）"
                return "- [\($0.state.displayName)] \($0.goal)\(cue)"
            }
            sections.append("【匹配伏笔】\n" + lines.joined(separator: "\n"))
        }
        return sections
    }

    private static func parseArguments(_ raw: String) -> JSONValue? {
        JSONValue.parse(raw)
    }

    private static func argumentString(_ args: JSONValue?, keys: [String]) -> String {
        for key in keys {
            guard let raw = args?[key]?.stringValue else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }

    private static func argumentInt(_ args: JSONValue?, keys: [String]) -> Int? {
        for key in keys {
            guard let value = args?[key] else { continue }
            if let intValue = value.intValue { return intValue }
            if let doubleValue = value.doubleValue { return Int(doubleValue) }
        }
        return nil
    }

    private static func argumentBool(_ args: JSONValue?, key: String) -> Bool? {
        args?[key]?.boolValue
    }

    private static func boundedOutput(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        let prefixSlice = String(text.prefix(maxChars))
        if let newlineRange = prefixSlice.range(of: "\n", options: .backwards),
           prefixSlice.distance(from: prefixSlice.startIndex, to: newlineRange.lowerBound) >= maxChars / 2 {
            return String(prefixSlice[..<newlineRange.lowerBound]) + "\n…（结果已按整行边界截断）"
        }
        return prefixSlice + "\n…（结果已截断）"
    }
}
