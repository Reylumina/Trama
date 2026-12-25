import Foundation

enum EntityKind: String, Codable, Hashable {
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
    var id: String
    var kind: EntityKind
    var name: String
    var aliases: [String]
    var triggerKeywords: [String]
    var activationMode: EntityActivationMode
    var summary: String
    var identity: String
    var voiceProfile: String
    var hardBoundaries: [String]
    var currentFactIDs: [String]
    var conflictWarnings: [String]
    var enabled: Bool
    /// 人工锁定：开启后后台自动同步、终态整理与离线审计不覆写基础设定字段（仍允许记录动态近况）。
    var isLocked: Bool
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
        let decodedActivation = try c.decode(EntityActivationMode.self, forKey: .activationMode)
        self.id = try c.decode(String.self, forKey: .id)
        self.kind = decodedKind
        self.name = try c.decode(String.self, forKey: .name)
        self.aliases = try c.decode([String].self, forKey: .aliases)
        self.triggerKeywords = try c.decode([String].self, forKey: .triggerKeywords)
        self.activationMode = decodedKind == .lore ? decodedActivation : .mentioned
        self.summary = try c.decode(String.self, forKey: .summary)
        self.identity = try c.decode(String.self, forKey: .identity)
        self.voiceProfile = try c.decode(String.self, forKey: .voiceProfile)
        self.hardBoundaries = try c.decode([String].self, forKey: .hardBoundaries)
        self.currentFactIDs = try c.decode([String].self, forKey: .currentFactIDs)
        self.conflictWarnings = try c.decode([String].self, forKey: .conflictWarnings)
        self.enabled = try c.decode(Bool.self, forKey: .enabled)
        self.isLocked = try c.decode(Bool.self, forKey: .isLocked)
        self.updatedAt = try c.decode(Date.self, forKey: .updatedAt)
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

        var oldWindowStart = max(0, editStart - 40)
        if oldWindowStart > 0 && oldWindowStart < nsUpdated.length {
            let ch = nsUpdated.character(at: oldWindowStart)
            if ch >= 0xDC00 && ch <= 0xDFFF {
                oldWindowStart -= 1
            }
        }
        let oldWindowEnd = editEnd + 40
        var newWindowEnd = min(nsUpdated.length, editStart + max(0, replacementUTF16Length) + 40)
        if newWindowEnd > oldWindowStart && newWindowEnd < nsUpdated.length {
            let tailCh = nsUpdated.character(at: newWindowEnd - 1)
            if tailCh >= 0xD800 && tailCh <= 0xDBFF {
                newWindowEnd -= 1
            }
        }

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

/// 对话历史分块可逆折叠边界：保留前部前缀稳定性并记录按步恢复存根。
struct ReFoldBoundary: Codable, Hashable {
    var boundaryTurnIndex: Int
    var stride: Int
    var foldedStepNotes: [Int: String]
    var deduplicatedStubs: [Int: String]

    init(
        boundaryTurnIndex: Int = 0,
        stride: Int = 4,
        foldedStepNotes: [Int: String] = [:],
        deduplicatedStubs: [Int: String] = [:]
    ) {
        self.boundaryTurnIndex = max(0, boundaryTurnIndex)
        self.stride = max(1, stride)
        self.foldedStepNotes = foldedStepNotes
        self.deduplicatedStubs = deduplicatedStubs
    }

    private enum CodingKeys: String, CodingKey {
        case boundaryTurnIndex, stride, foldedStepNotes, deduplicatedStubs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedStride = try c.decode(Int.self, forKey: .stride)
        self.boundaryTurnIndex = try c.decode(Int.self, forKey: .boundaryTurnIndex)
        self.stride = max(1, decodedStride)
        self.foldedStepNotes = try c.decode([Int: String].self, forKey: .foldedStepNotes)
        self.deduplicatedStubs = try c.decode([Int: String].self, forKey: .deduplicatedStubs)
    }

    /// 历史消息被删改、撤回或重插后，清理从受影响轮次起的折叠边界与存根，防止错位覆盖后续短消息。
    mutating func invalidate(fromTurnIndex turnIndex: Int) {
        if turnIndex <= 0 {
            boundaryTurnIndex = 0
            foldedStepNotes = [:]
            deduplicatedStubs = [:]
            return
        }
        let safeStride = max(1, stride)
        boundaryTurnIndex = min(boundaryTurnIndex, (turnIndex / safeStride) * safeStride)
        foldedStepNotes = foldedStepNotes.filter { $0.key < boundaryTurnIndex }
        deduplicatedStubs = deduplicatedStubs.filter { $0.key < turnIndex }
    }
}

/// 静态中文文风密度检查报告：记录每千字频次指标与标红原文片段。
struct StyleLintReport: Codable, Hashable {
    var metricsPer1KChars: [String: Double]
    var flaggedSpans: [TextSpanAnchor]
    var checkedAt: Date

    init(
        metricsPer1KChars: [String: Double] = [:],
        flaggedSpans: [TextSpanAnchor] = [],
        checkedAt: Date = Date()
    ) {
        self.metricsPer1KChars = metricsPer1KChars
        self.flaggedSpans = flaggedSpans
        self.checkedAt = checkedAt
    }
}

/// 本书文风档案：保存仿写模板、笔记与代表性示范节选。
struct StyleDistillation: Codable, Hashable {
    var styleTemplate: String
    var styleNotes: String
    var centroidExemplar: CorpusEntry?
    var exemplars: [CorpusEntry]
    /// 全书对白占比基线（0.0–1.0），用于筛选范例与纠正尾段对白过多。
    var baselineDialogueRatio: Double?

    var isEmpty: Bool {
        styleTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && styleNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && centroidExemplar == nil
            && exemplars.isEmpty
    }

    init(
        styleTemplate: String = "",
        styleNotes: String = "",
        centroidExemplar: CorpusEntry? = nil,
        exemplars: [CorpusEntry] = [],
        baselineDialogueRatio: Double? = nil
    ) {
        self.styleTemplate = styleTemplate
        self.styleNotes = styleNotes
        self.centroidExemplar = centroidExemplar
        self.exemplars = exemplars
        self.baselineDialogueRatio = baselineDialogueRatio
    }
}
