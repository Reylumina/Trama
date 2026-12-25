import CoreModelKit
import CoreTextKit
import Foundation

enum EntityKind: String, Codable, Hashable, CaseIterable {
    case character
    case location
    case artifact
    case lore

    var displayName: String {
        switch self {
        case .character: return "人物"
        case .location: return "地点"
        case .artifact: return "物件"
        case .lore: return "世界观"
        }
    }

    var identityLabel: String {
        switch self {
        case .character: return "身份"
        case .location: return "位置与类型"
        case .artifact: return "归属与类型"
        case .lore: return "所属类别"
        }
    }

    var summaryLabel: String {
        switch self {
        case .character: return "性格与背景"
        case .location: return "布局与氛围"
        case .artifact: return "外观与用途"
        case .lore: return "词条内容"
        }
    }

    var boundariesLabel: String {
        switch self {
        case .character: return "行为底线"
        case .location: return "空间限制"
        case .artifact: return "使用代价与限制"
        case .lore: return "核心规则与例外"
        }
    }

    var markdownOverviewHeading: String {
        switch self {
        case .character: return "身份与摘要"
        case .location: return "布局与氛围"
        case .artifact: return "归属与用途"
        case .lore: return "词条概述"
        }
    }
}

/// 档案进入上下文的方式：正文或指令提及时带入，或固定写入静态前缀。
enum EntityActivationMode: String, Codable, Hashable, CaseIterable {
    case mentioned
    case always

    var displayName: String {
        switch self {
        case .mentioned: return "按关键词触发"
        case .always: return "始终生效"
        }
    }
}

/// 按单个实体拆分的独立档案页，支持按需按页读写。
struct EntityPage: Identifiable, Codable, Hashable {
    enum ActivationModeDefault: DefaultValueProvider {
        static let defaultValue: EntityActivationMode = .mentioned
    }

    var id: String
    var kind: EntityKind
    var name: String
    @DefaultEmptyArray<String> var aliases: [String]
    @DefaultEmptyArray<String> var triggerKeywords: [String]
    @Default<ActivationModeDefault> var activationMode: EntityActivationMode
    @DefaultEmptyString var summary: String
    @DefaultEmptyString var identity: String
    @DefaultEmptyString var voiceProfile: String
    @DefaultEmptyArray<String> var hardBoundaries: [String]
    @DefaultEmptyArray<String> var currentFactIDs: [String]
    @DefaultEmptyArray<String> var conflictWarnings: [String]
    @DefaultTrue var enabled: Bool
    /// 人工锁定：开启后后台自动同步、终态整理与离线审计不覆写基础设定字段（仍允许记录动态近况）。
    @DefaultFalse var isLocked: Bool
    var updatedAt: Date

    init(
        id: String = UUID().uuidString,
        kind: EntityKind,
        name: String,
        aliases: [String] = [],
        triggerKeywords: [String] = [],
        activationMode: EntityActivationMode = .mentioned,
        summary: String = "",
        identity: String = "",
        voiceProfile: String = "",
        hardBoundaries: [String] = [],
        currentFactIDs: [String] = [],
        conflictWarnings: [String] = [],
        enabled: Bool = true,
        isLocked: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.aliases = aliases
        self.triggerKeywords = triggerKeywords
        self.activationMode = kind == .lore ? activationMode : .mentioned
        self.summary = summary
        self.identity = identity
        self.voiceProfile = voiceProfile
        self.hardBoundaries = hardBoundaries
        self.currentFactIDs = currentFactIDs
        self.conflictWarnings = conflictWarnings
        self.enabled = enabled
        self.isLocked = isLocked
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, name, aliases, triggerKeywords, activationMode, summary, identity
        case voiceProfile, hardBoundaries, currentFactIDs, conflictWarnings, enabled, isLocked
        case updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedKind = try c.decode(EntityKind.self, forKey: .kind)
        let decodedActivation = try c.decodeIfPresent(EntityActivationMode.self, forKey: .activationMode) ?? .mentioned
        self.id = try c.decode(String.self, forKey: .id)
        self.kind = decodedKind
        self.name = try c.decode(String.self, forKey: .name)
        self.aliases = try c.decode(Default<EmptyArrayDefault<String>>.self, forKey: .aliases).wrappedValue
        self.triggerKeywords = try c.decode(Default<EmptyArrayDefault<String>>.self, forKey: .triggerKeywords).wrappedValue
        self.activationMode = decodedKind == .lore ? decodedActivation : .mentioned
        self.summary = try c.decode(Default<EmptyStringDefault>.self, forKey: .summary).wrappedValue
        self.identity = try c.decode(Default<EmptyStringDefault>.self, forKey: .identity).wrappedValue
        self.voiceProfile = try c.decode(Default<EmptyStringDefault>.self, forKey: .voiceProfile).wrappedValue
        self.hardBoundaries = try c.decode(Default<EmptyArrayDefault<String>>.self, forKey: .hardBoundaries).wrappedValue
        self.currentFactIDs = try c.decode(Default<EmptyArrayDefault<String>>.self, forKey: .currentFactIDs).wrappedValue
        self.conflictWarnings = try c.decode(Default<EmptyArrayDefault<String>>.self, forKey: .conflictWarnings).wrappedValue
        self.enabled = try c.decode(Default<TrueDefault>.self, forKey: .enabled).wrappedValue
        self.isLocked = try c.decode(Default<FalseDefault>.self, forKey: .isLocked).wrappedValue
        self.updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }

    /// 将重复实体合并进当前档案；别名清洗策略由调用层注入，账本层不反向依赖实体解析器。
    func merged(
        with source: EntityPage,
        preferredName: String? = nil,
        extraAliases: [String] = [],
        now: Date = Date(),
        aliasSanitizer: ([String], String) -> [String] = EntityPage.defaultAliasSanitizer
    ) -> EntityPage {
        var merged = self
        if let rawPreferred = preferredName, !rawPreferred.isEmpty {
            if let accepted = aliasSanitizer([rawPreferred], self.name).first {
                merged.name = accepted
            }
        }

        let extraNames = [self.name, source.name]
        merged.aliases = aliasSanitizer(
            self.aliases + source.aliases + extraNames + extraAliases,
            merged.name
        )
        merged.triggerKeywords = NarrativeTextUtilities.deduplicatedNonEmptyStrings(
            self.triggerKeywords + source.triggerKeywords
        )
        if merged.kind == .lore, source.activationMode == .always {
            merged.activationMode = .always
        }
        merged.identity = NarrativeTextUtilities.appendUniqueSentences(self.identity, source.identity)
        merged.summary = NarrativeTextUtilities.appendUniqueSentences(self.summary, source.summary)
        if merged.kind == .character {
            merged.voiceProfile = NarrativeTextUtilities.appendUniqueSentences(
                self.voiceProfile,
                source.voiceProfile
            )
        }
        merged.hardBoundaries = NarrativeTextUtilities.deduplicatedNonEmptyStrings(
            self.hardBoundaries + source.hardBoundaries
        )
        merged.conflictWarnings = NarrativeTextUtilities.deduplicatedNonEmptyStrings(
            self.conflictWarnings + source.conflictWarnings
        )
        merged.currentFactIDs = NarrativeTextUtilities.deduplicatedNonEmptyStrings(
            self.currentFactIDs + source.currentFactIDs
        )
        merged.enabled = self.enabled || source.enabled
        merged.updatedAt = max(self.updatedAt, max(source.updatedAt, now))
        return merged
    }

    static func defaultAliasSanitizer(
        _ aliases: [String],
        canonicalName: String
    ) -> [String] {
        let canonicalKey = NarrativeTextUtilities.comparisonKey(canonicalName)
        return NarrativeTextUtilities.deduplicatedNonEmptyStrings(aliases).filter {
            NarrativeTextUtilities.comparisonKey($0) != canonicalKey
        }
    }

    /// 渲染为结构化 Markdown 文档，供实体查看与按需工具读取使用。
    func renderedMarkdown(
        resolvedFacts: [WorldFactEvent],
        beliefs: [EpistemicBelief],
        relatedEvents: [EpisodicEvent] = []
    ) -> String {
        var sections: [String] = ["# \(name)"]
        var metaLines: [String] = []
        if !aliases.isEmpty {
            metaLines.append("- 别名：\(aliases.joined(separator: "、"))")
        }
        if kind == .lore {
            metaLines.append("- 生效方式：\(activationMode.displayName)")
        }
        if !triggerKeywords.isEmpty {
            metaLines.append("- 触发词：\(triggerKeywords.joined(separator: "、"))")
        }
        if !metaLines.isEmpty {
            sections.append(metaLines.joined(separator: "\n"))
        }

        var overview: [String] = []
        let cleanIdentity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanIdentity.isEmpty { overview.append(cleanIdentity) }
        if !cleanSummary.isEmpty, cleanSummary != cleanIdentity {
            overview.append(cleanSummary)
        }
        if !overview.isEmpty {
            sections.append("## \(kind.markdownOverviewHeading)\n" + overview.joined(separator: "\n"))
        }

        let cleanVoice = voiceProfile.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .character, !cleanVoice.isEmpty {
            sections.append("## 声音档案\n" + cleanVoice)
        }

        if !hardBoundaries.isEmpty {
            let lines = hardBoundaries.map { "- \($0)" }
            sections.append("## \(kind.boundariesLabel)\n" + lines.joined(separator: "\n"))
        }

        let ownFacts = resolvedFacts
            .filter { $0.entityID == id && !$0.isRetracted }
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
            sections.append("## 当前事实\n" + lines.joined(separator: "\n"))
        }

        let ownBeliefs = beliefs
            .filter { $0.characterID == id }
            .sorted { lhs, rhs in
                if lhs.topic != rhs.topic { return lhs.topic < rhs.topic }
                return lhs.id < rhs.id
            }
        if (kind == .character || !ownBeliefs.isEmpty), !ownBeliefs.isEmpty {
            let lines = ownBeliefs.map { belief in
                let secretTag = belief.knowsSecret ? "已掌握" : "尚未知晓/存在盲区"
                return "- [\(secretTag)] \(belief.topic)：\(belief.believedTruth)"
            }
            sections.append("## 角色认知 B[c]\n" + lines.joined(separator: "\n"))
        }

        if !conflictWarnings.isEmpty {
            let lines = conflictWarnings.map { "- [冲突] \($0)" }
            sections.append("## 待确认冲突\n" + lines.joined(separator: "\n"))
        }

        if !relatedEvents.isEmpty {
            let lines = relatedEvents.prefix(6).map { "- \($0.formattedSummaryLine)" }
            sections.append("## 关联关键事件\n" + lines.joined(separator: "\n"))
        }

        return sections.joined(separator: "\n\n")
    }
}

/// 关键事件状态：区分仍待推进的进行中事件与因果已闭合的完结事件。
enum EpisodicEventStatus: String, Codable, Hashable, CaseIterable {
    case ongoing
    case resolved

    var displayName: String {
        switch self {
        case .ongoing: return "进行中"
        case .resolved: return "已完结"
        }
    }
}

/// 结构化情节关键事件：桥接零散剧情节拍与高阶金字塔摘要，保留因果链、参与实体与故事线归属。
struct EpisodicEvent: Identifiable, Codable, Hashable {
    var id: String
    var title: String
    var arcTitle: String
    var scene: String
    var participantEntityIDs: [String]
    var cause: String
    var development: String
    var outcome: String
    var status: EpisodicEventStatus
    var authority: AuthorityRank
    var quoteAnchor: TextSpanAnchor?
    /// 事件在正文中首次出现的 UTF-16 偏移，用于保持剧情时间线自然顺序而不因后期编辑漂移。
    var firstSeenUTF16Offset: Int?
    var nodeID: String
    var updatedAt: Date

    var formattedSummaryLine: String {
        var header = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArc = arcTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanArc.isEmpty {
            header += " [\(cleanArc)]"
        }
        let cleanScene = scene.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanScene.isEmpty {
            header += "（\(cleanScene)）"
        }
        var clauses: [String] = []
        let cleanCause = cause.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDev = development.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOutcome = outcome.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanCause.isEmpty { clauses.append("起因：\(cleanCause)") }
        if !cleanDev.isEmpty { clauses.append("经过：\(cleanDev)") }
        if !cleanOutcome.isEmpty { clauses.append("结果：\(cleanOutcome)") }
        return clauses.isEmpty ? header : header + "｜" + clauses.joined(separator: "｜")
    }

    init(
        id: String = UUID().uuidString,
        title: String,
        arcTitle: String = "",
        scene: String = "",
        participantEntityIDs: [String] = [],
        cause: String = "",
        development: String = "",
        outcome: String = "",
        status: EpisodicEventStatus = .ongoing,
        authority: AuthorityRank = .canonProseQuote,
        quoteAnchor: TextSpanAnchor? = nil,
        firstSeenUTF16Offset: Int? = nil,
        nodeID: String = "root",
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.arcTitle = arcTitle
        self.scene = scene
        self.participantEntityIDs = participantEntityIDs
        self.cause = cause
        self.development = development
        self.outcome = outcome
        self.status = status
        self.authority = authority
        self.quoteAnchor = quoteAnchor
        self.firstSeenUTF16Offset = firstSeenUTF16Offset ?? quoteAnchor?.utf16Start
        self.nodeID = nodeID
        self.updatedAt = updatedAt
    }
}

/// 分层叙事时间摘要：由远及近保留卷纲、跨场情节闭包与近期场次卡片。
struct NarrativePyramid: Codable, Hashable {
    var volumeOneLiners: [String]
    var closedPlotlines: [String]
    var recentSceneCards: [String]
    var anchorIndexVersion: UInt64

    init(
        volumeOneLiners: [String] = [],
        closedPlotlines: [String] = [],
        recentSceneCards: [String] = [],
        anchorIndexVersion: UInt64 = 0
    ) {
        self.volumeOneLiners = volumeOneLiners
        self.closedPlotlines = closedPlotlines
        self.recentSceneCards = recentSceneCards
        self.anchorIndexVersion = anchorIndexVersion
    }
}

struct NarrativePyramidPatch: Codable, Hashable {
    var addedVolumeOneLiners: [String]
    var addedClosedPlotlines: [String]
    var addedRecentSceneCards: [String]
    var consumedRecentSceneCardsCount: Int
    var consumedClosedPlotlinesCount: Int
    var anchorIndexVersion: UInt64?

    init(
        addedVolumeOneLiners: [String] = [],
        addedClosedPlotlines: [String] = [],
        addedRecentSceneCards: [String] = [],
        consumedRecentSceneCardsCount: Int = 0,
        consumedClosedPlotlinesCount: Int = 0,
        anchorIndexVersion: UInt64? = nil
    ) {
        self.addedVolumeOneLiners = addedVolumeOneLiners
        self.addedClosedPlotlines = addedClosedPlotlines
        self.addedRecentSceneCards = addedRecentSceneCards
        self.consumedRecentSceneCardsCount = consumedRecentSceneCardsCount
        self.consumedClosedPlotlinesCount = consumedClosedPlotlinesCount
        self.anchorIndexVersion = anchorIndexVersion
    }
}

enum AnchorKind: String, Codable, Hashable {
    case entityMention
    case location
    case artifactOrCount
    case timeMarker
}

/// 基于确定性规则抽取的原文细节定位点，不消耗模型请求。
struct MechanicalAnchor: Identifiable, Codable, Hashable {
    var id: String
    var kind: AnchorKind
    var surfaceText: String
    var canonicalEntityID: String?
    var span: TextSpanAnchor

    init(
        id: String = UUID().uuidString,
        kind: AnchorKind,
        surfaceText: String,
        canonicalEntityID: String? = nil,
        span: TextSpanAnchor
    ) {
        self.id = id
        self.kind = kind
        self.surfaceText = surfaceText
        self.canonicalEntityID = canonicalEntityID
        self.span = span
    }
}

/// 原文机械定位索引，查询时严格遵守因果偏移截断以防泄露后续正文。
struct AnchorIndex: Codable, Hashable {
    var version: UInt64
    var anchors: [MechanicalAnchor]
    var indexedUTF16Length: Int

    init(
        version: UInt64 = 0,
        anchors: [MechanicalAnchor] = [],
        indexedUTF16Length: Int = 0
    ) {
        self.version = version
        self.anchors = anchors
        self.indexedUTF16Length = indexedUTF16Length
    }

    func anchors(beforeUTF16 causalLimit: Int?) -> [MechanicalAnchor] {
        guard let causalLimit else { return anchors }
        return anchors.filter { anchor in
            anchor.span.utf16Start + anchor.span.utf16Length <= causalLimit
        }
    }

    func anchors(
        matching query: String,
        beforeUTF16 causalLimit: Int? = nil
    ) -> [MechanicalAnchor] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let scoped = anchors(beforeUTF16: causalLimit)
        guard !needle.isEmpty else { return scoped }
        return scoped.filter { anchor in
            anchor.surfaceText.localizedCaseInsensitiveContains(needle)
                || anchor.span.quote.localizedCaseInsensitiveContains(needle)
        }
    }

    /// 局部正文改写后增量更新锚点：移除受影响窗内旧锚点、平移下游 UTF-16 偏移并仅重抽邻域窗。
    mutating func adjustForEdit(
        range: NSRange,
        replacementUTF16Length: Int,
        updatedText: String,
        knownEntities: [EntityPage]
    ) {
        let nsUpdated = updatedText as NSString
        let editStart = max(0, range.location)
        let editEnd = max(editStart, editStart + max(0, range.length))
        let delta = max(0, replacementUTF16Length) - max(0, range.length)

        let oldWindowStart = UTF16Boundary.alignBackward(max(0, editStart - 40), in: nsUpdated)
        let oldWindowEnd = editEnd + 40
        let newWindowEnd = UTF16Boundary.alignEndExcludingDanglingLead(
            min(nsUpdated.length, editStart + max(0, replacementUTF16Length) + 40),
            in: nsUpdated,
            minEnd: oldWindowStart
        )

        let safePageSize = max(1, FileStore.bodyPageSize)
        var preserved: [MechanicalAnchor] = []
        preserved.reserveCapacity(anchors.count)
        for var anchor in anchors {
            let anchorStart = anchor.span.utf16Start
            let anchorEnd = anchorStart + anchor.span.utf16Length
            if anchorEnd > oldWindowStart && anchorStart < oldWindowEnd {
                continue
            }
            if anchorStart >= oldWindowEnd {
                anchor.span.utf16Start = max(0, anchorStart + delta)
                anchor.span.pageIndex = anchor.span.utf16Start / safePageSize
            }
            preserved.append(anchor)
        }

        let windowLen = max(0, newWindowEnd - oldWindowStart)
        let refreshed: [MechanicalAnchor]
        if windowLen > 0 {
            let windowText = nsUpdated.substring(with: NSRange(location: oldWindowStart, length: windowLen))
            refreshed = AnchorExtractor.extract(
                from: windowText,
                knownEntities: knownEntities,
                pageIndex: oldWindowStart / FileStore.bodyPageSize,
                baseUTF16Offset: oldWindowStart
            )
        } else {
            refreshed = []
        }

        var seenIDs = Set<String>()
        anchors = (preserved + refreshed)
            .filter { seenIDs.insert($0.id).inserted }
            .sorted { lhs, rhs in
                if lhs.span.utf16Start != rhs.span.utf16Start {
                    return lhs.span.utf16Start < rhs.span.utf16Start
                }
                return lhs.id < rhs.id
            }
        version &+= 1
        indexedUTF16Length = nsUpdated.length
    }
}

