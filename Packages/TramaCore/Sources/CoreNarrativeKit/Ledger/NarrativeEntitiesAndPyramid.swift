import CoreModelKit
import CoreTextKit
import Foundation

public enum EntityKind: String, Codable, Hashable, CaseIterable, Sendable {
    case character
    case location
    case artifact
    case lore

    public var displayName: String {
        switch self {
        case .character: return "人物"
        case .location: return "地点"
        case .artifact: return "物件"
        case .lore: return "世界观"
        }
    }

    public var identityLabel: String {
        switch self {
        case .character: return "身份"
        case .location: return "位置与类型"
        case .artifact: return "归属与类型"
        case .lore: return "所属类别"
        }
    }

    public var summaryLabel: String {
        switch self {
        case .character: return "性格与背景"
        case .location: return "布局与氛围"
        case .artifact: return "外观与用途"
        case .lore: return "词条内容"
        }
    }

    public var boundariesLabel: String {
        switch self {
        case .character: return "行为底线"
        case .location: return "空间限制"
        case .artifact: return "使用代价与限制"
        case .lore: return "核心规则与例外"
        }
    }

    public var markdownOverviewHeading: String {
        switch self {
        case .character: return "身份与摘要"
        case .location: return "布局与氛围"
        case .artifact: return "归属与用途"
        case .lore: return "词条概述"
        }
    }
}

/// 档案进入上下文的方式：正文或指令提及时带入，或固定写入静态前缀。
public enum EntityActivationMode: String, Codable, Hashable, CaseIterable, Sendable {
    case mentioned
    case always

    public var displayName: String {
        switch self {
        case .mentioned: return "按关键词触发"
        case .always: return "始终生效"
        }
    }
}

/// 按单个实体拆分的独立档案页，支持按需按页读写。
public struct EntityPage: Identifiable, Codable, Hashable, Sendable {
    public enum ActivationModeDefault: DefaultValueProvider {
        public static let defaultValue: EntityActivationMode = .mentioned
    }

    public var id: String
    public var kind: EntityKind
    public var name: String
    @DefaultEmptyArray<String> public var aliases: [String]
    @DefaultEmptyArray<String> public var triggerKeywords: [String]
    @Default<ActivationModeDefault> public var activationMode: EntityActivationMode
    @DefaultEmptyString public var summary: String
    @DefaultEmptyString public var identity: String
    @DefaultEmptyString public var voiceProfile: String
    @DefaultEmptyArray<String> public var hardBoundaries: [String]
    @DefaultEmptyArray<String> public var currentFactIDs: [String]
    @DefaultEmptyArray<String> public var conflictWarnings: [String]
    @DefaultTrue public var enabled: Bool
    /// 人工锁定：开启后后台自动同步、终态整理与离线审计不覆写基础设定字段（仍允许记录动态近况）。
    @DefaultFalse public var isLocked: Bool
    public var updatedAt: Date

    public init(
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

    public init(from decoder: Decoder) throws {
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
    public func merged(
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
        merged.triggerKeywords = NarrativeText.deduplicatedNonEmptyStrings(
            self.triggerKeywords + source.triggerKeywords
        )
        if merged.kind == .lore, source.activationMode == .always {
            merged.activationMode = .always
        }
        merged.identity = NarrativeText.appendUniqueSentences(self.identity, source.identity)
        merged.summary = NarrativeText.appendUniqueSentences(self.summary, source.summary)
        if merged.kind == .character {
            merged.voiceProfile = NarrativeText.appendUniqueSentences(
                self.voiceProfile,
                source.voiceProfile
            )
        }
        merged.hardBoundaries = NarrativeText.deduplicatedNonEmptyStrings(
            self.hardBoundaries + source.hardBoundaries
        )
        merged.conflictWarnings = NarrativeText.deduplicatedNonEmptyStrings(
            self.conflictWarnings + source.conflictWarnings
        )
        merged.currentFactIDs = NarrativeText.deduplicatedNonEmptyStrings(
            self.currentFactIDs + source.currentFactIDs
        )
        merged.enabled = self.enabled || source.enabled
        merged.updatedAt = max(self.updatedAt, max(source.updatedAt, now))
        return merged
    }

    public static func defaultAliasSanitizer(
        _ aliases: [String],
        canonicalName: String
    ) -> [String] {
        let canonicalKey = NarrativeText.comparisonKey(canonicalName)
        return NarrativeText.deduplicatedNonEmptyStrings(aliases).filter {
            NarrativeText.comparisonKey($0) != canonicalKey
        }
    }

    /// 结构化分节，供 Markdown 渲染与按需工具读取共用。
    public func markdownSections(
        resolvedFacts: [WorldFactEvent],
        beliefs: [EpistemicBelief],
        relatedEvents: [EpisodicEvent] = []
    ) -> [(title: String, body: String)] {
        var sections: [(title: String, body: String)] = []

        var overview: [String] = []
        let cleanIdentity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanIdentity.isEmpty { overview.append(cleanIdentity) }
        if !cleanSummary.isEmpty, cleanSummary != cleanIdentity {
            overview.append(cleanSummary)
        }
        if !overview.isEmpty {
            sections.append((kind.markdownOverviewHeading, overview.joined(separator: "\n")))
        }

        let cleanVoice = voiceProfile.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .character, !cleanVoice.isEmpty {
            sections.append(("声音档案", cleanVoice))
        }

        if !hardBoundaries.isEmpty {
            sections.append((kind.boundariesLabel, hardBoundaries.map { "- \($0)" }.joined(separator: "\n")))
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
            sections.append(("当前事实", lines.joined(separator: "\n")))
        }

        let ownBeliefs = beliefs
            .filter { $0.characterID == id }
            .sorted { lhs, rhs in
                if lhs.topic != rhs.topic { return lhs.topic < rhs.topic }
                return lhs.id < rhs.id
            }
        if !ownBeliefs.isEmpty {
            let lines = ownBeliefs.map { belief in
                let secretTag = belief.knowsSecret ? "已掌握" : "尚未知晓/存在盲区"
                return "- [\(secretTag)] \(belief.topic)：\(belief.believedTruth)"
            }
            sections.append(("角色认知 B[c]", lines.joined(separator: "\n")))
        }

        if !conflictWarnings.isEmpty {
            sections.append(("待确认冲突", conflictWarnings.map { "- [冲突] \($0)" }.joined(separator: "\n")))
        }

        if !relatedEvents.isEmpty {
            sections.append(("关联关键事件", relatedEvents.prefix(6).map { "- \($0.formattedSummaryLine)" }.joined(separator: "\n")))
        }

        return sections
    }

    /// 渲染为结构化 Markdown 文档，供实体查看与按需工具读取使用。
    public func renderedMarkdown(
        resolvedFacts: [WorldFactEvent],
        beliefs: [EpistemicBelief],
        relatedEvents: [EpisodicEvent] = []
    ) -> String {
        var parts: [String] = ["# \(name)"]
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
            parts.append(metaLines.joined(separator: "\n"))
        }
        for section in markdownSections(
            resolvedFacts: resolvedFacts,
            beliefs: beliefs,
            relatedEvents: relatedEvents
        ) {
            parts.append("## \(section.title)\n\(section.body)")
        }
        return parts.joined(separator: "\n\n")
    }
}

/// 关键事件状态：区分仍待推进的进行中事件与因果已闭合的完结事件。
public enum EpisodicEventStatus: String, Codable, Hashable, CaseIterable, Sendable {
    case ongoing
    case resolved

    public var displayName: String {
        switch self {
        case .ongoing: return "进行中"
        case .resolved: return "已完结"
        }
    }
}

/// 结构化情节关键事件：桥接零散剧情节拍与高阶金字塔摘要，保留因果链、参与实体与故事线归属。
public struct EpisodicEvent: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var arcTitle: String
    public var scene: String
    public var participantEntityIDs: [String]
    public var cause: String
    public var development: String
    public var outcome: String
    public var status: EpisodicEventStatus
    public var authority: AuthorityRank
    public var quoteAnchor: TextSpanAnchor?
    /// 事件在正文中首次出现的 UTF-16 偏移，用于保持剧情时间线自然顺序而不因后期编辑漂移。
    public var firstSeenUTF16Offset: Int?
    public var nodeID: String
    public var updatedAt: Date

    public var formattedSummaryLine: String {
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

    public init(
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
public struct NarrativePyramid: Codable, Hashable, Sendable {
    public var volumeOneLiners: [String]
    public var closedPlotlines: [String]
    public var recentSceneCards: [String]
    public var anchorIndexVersion: UInt64

    public init(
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

public struct NarrativePyramidPatch: Codable, Hashable, Sendable {
    public var addedVolumeOneLiners: [String]
    public var addedClosedPlotlines: [String]
    public var addedRecentSceneCards: [String]
    public var consumedRecentSceneCardsCount: Int
    public var consumedClosedPlotlinesCount: Int
    public var anchorIndexVersion: UInt64?

    public init(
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

public enum AnchorKind: String, Codable, Hashable, Sendable {
    case entityMention
    case location
    case artifactOrCount
    case timeMarker
}

/// 基于确定性规则抽取的原文细节定位点，不消耗模型请求。
public struct MechanicalAnchor: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var kind: AnchorKind
    public var surfaceText: String
    public var canonicalEntityID: String?
    public var span: TextSpanAnchor

    public init(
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
public struct AnchorIndex: Codable, Hashable, Sendable {
    public var version: UInt64
    public var anchors: [MechanicalAnchor]
    public var indexedUTF16Length: Int

    public init(
        version: UInt64 = 0,
        anchors: [MechanicalAnchor] = [],
        indexedUTF16Length: Int = 0
    ) {
        self.version = version
        self.anchors = anchors
        self.indexedUTF16Length = indexedUTF16Length
    }

    public func anchors(beforeUTF16 causalLimit: Int?) -> [MechanicalAnchor] {
        guard let causalLimit else { return anchors }
        return anchors.filter { anchor in
            anchor.span.utf16Start + anchor.span.utf16Length <= causalLimit
        }
    }

    public func anchors(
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
    public mutating func adjustForEdit(
        range: NSRange,
        replacementUTF16Length: Int,
        updatedText: String,
        knownEntities: [EntityPage],
        baseUTF16Offset: Int = 0
    ) {
        let nsUpdated = updatedText as NSString
        let safeBase = max(0, baseUTF16Offset)
        let safeOldLength = max(0, range.length)
        let safeNewLength = max(0, replacementUTF16Length)
        let editStart = max(0, range.location)
        let editEnd = max(editStart, editStart + safeOldLength)
        let delta = safeNewLength - safeOldLength

        let oldWindowStart: Int
        let localWindowStart: Int
        let localWindowEnd: Int
        if nsUpdated.length > 0 {
            let localEditStart = max(0, min(nsUpdated.length, editStart - safeBase))
            localWindowStart = UTF16Boundary.alignBackward(max(0, localEditStart - 40), in: nsUpdated)
            localWindowEnd = UTF16Boundary.alignEndExcludingDanglingLead(
                min(nsUpdated.length, localEditStart + safeNewLength + 40),
                in: nsUpdated,
                minEnd: localWindowStart
            )
            oldWindowStart = safeBase + localWindowStart
        } else {
            localWindowStart = 0
            localWindowEnd = 0
            oldWindowStart = max(0, editStart - 40)
        }
        let oldWindowEnd = editEnd + 40

        let safePageSize = max(1, ManuscriptPaging.bodyPageSize)
        var preserved: [MechanicalAnchor] = []
        preserved.reserveCapacity(anchors.count)
        for var anchor in anchors {
            let anchorStart = anchor.span.utf16Start
            let anchorEnd = anchorStart + anchor.span.utf16Length
            if anchorEnd > oldWindowStart && anchorStart < oldWindowEnd {
                continue
            }
            if anchorStart >= oldWindowEnd {
                let expectedAutoID = AnchorExtractor.anchorID(
                    kind: anchor.kind,
                    utf16Start: anchorStart,
                    surface: anchor.surfaceText
                )
                anchor.span.utf16Start = max(0, anchorStart + delta)
                anchor.span.pageIndex = anchor.span.utf16Start / safePageSize
                if anchor.id == expectedAutoID {
                    anchor.id = AnchorExtractor.anchorID(
                        kind: anchor.kind,
                        utf16Start: anchor.span.utf16Start,
                        surface: anchor.surfaceText
                    )
                }
            }
            preserved.append(anchor)
        }

        let windowLen = max(0, localWindowEnd - localWindowStart)
        let refreshed: [MechanicalAnchor]
        if windowLen > 0 {
            let windowText = nsUpdated.substring(with: NSRange(location: localWindowStart, length: windowLen))
            let globalWindowStart = safeBase + localWindowStart
            refreshed = AnchorExtractor.extract(
                from: windowText,
                knownEntities: knownEntities,
                pageIndex: globalWindowStart / safePageSize,
                baseUTF16Offset: globalWindowStart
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
        indexedUTF16Length = nsUpdated.length > 0
            ? max(safeBase + nsUpdated.length, max(0, indexedUTF16Length + delta))
            : max(0, indexedUTF16Length + delta)
    }
}

