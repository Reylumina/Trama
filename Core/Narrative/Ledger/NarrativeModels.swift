import CryptoKit
import Foundation

/// 精确原文定位锚点：绑定正文页码、UTF-16 范围、逐字引用与段落哈希，使状态变更与回溯均可定位至原始正文。
struct TextSpanAnchor: Codable, Hashable {
    var pageIndex: Int
    var utf16Start: Int
    var utf16Length: Int
    var quote: String
    var paragraphHash: String

    init(
        pageIndex: Int = 0,
        utf16Start: Int = 0,
        utf16Length: Int = 0,
        quote: String = "",
        paragraphHash: String = ""
    ) {
        self.pageIndex = pageIndex
        self.utf16Start = utf16Start
        self.utf16Length = utf16Length
        self.quote = quote
        self.paragraphHash = paragraphHash
    }

    static func make(
        pageIndex: Int = 0,
        utf16Start: Int,
        utf16Length: Int,
        quote: String,
        paragraphText: String? = nil
    ) -> TextSpanAnchor {
        let basis = (paragraphText ?? quote).trimmingCharacters(in: .whitespacesAndNewlines)
        let hash = String(ContentHash.of(basis).prefix(16))
        return TextSpanAnchor(
            pageIndex: max(0, pageIndex),
            utf16Start: max(0, utf16Start),
            utf16Length: max(0, utf16Length),
            quote: quote,
            paragraphHash: hash
        )
    }
}

/// 三级事实权威等级：确保低权威推断无法覆写高权威设定。
enum AuthorityRank: Int, Codable, Hashable, Comparable {
    /// 后台增量抽取的推断结果
    case inferredByAI = 1
    /// 采纳落盘正文中逐字引用确立的事实
    case canonProseQuote = 2
    /// 作者手动编辑或确认，拥有最高优先级
    case authorDirective = 3

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// 客观世界事实单步事件：记录实体属性变化、来源节点、权威等级与原文引用锚点。
struct WorldFactEvent: Identifiable, Codable, Hashable {
    enum StandardAttribute {
        static let location = "location"
        static let possession = "possession"
        static let condition = "condition"
        static let relation = "relation"
        static let lore = "lore"
        static let goal = "goal"
        static let personality = "personality"
        static let status = "status"
        static let owner = "owner"
    }

    var id: String
    var entityID: String
    var attribute: String
    var value: String
    var nodeID: String
    var authority: AuthorityRank
    var supersedesEventID: String?
    var quoteAnchor: TextSpanAnchor?
    var isRetracted: Bool
    var createdAt: Date

    var slotKey: String { "\(entityID)\u{1F}\(attribute)" }

    /// 规范化动态事实属性槽位：拦截瞬时动作/流水账字段，并将中英文同义属性归一至稳定键名以实现时间线覆写。
    static func canonicalAttribute(
        _ raw: String,
        entityKind: EntityKind? = nil
    ) -> String? {
        _ = entityKind
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalizedColon = trimmed.replacingOccurrences(of: "：", with: ":")

        let headLower = AttributeNormalizer.stripTimeModifiers(normalizedColon).lowercased()
        if AttributeNormalizer.blockedTransientTokens.contains(headLower)
            || AttributeNormalizer.blockedTransientTokens.contains(trimmed.lowercased()) {
            return nil
        }

        if let colonIndex = normalizedColon.firstIndex(of: ":") {
            let prefixRaw = String(normalizedColon[..<colonIndex])
            let bodyRaw = String(normalizedColon[normalizedColon.index(after: colonIndex)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let resolved = AttributeNormalizer.resolveScopedAttribute(
                prefixRaw: prefixRaw,
                bodyRaw: bodyRaw,
                fallback: trimmed
            ) {
                return resolved
            }
            if AttributeNormalizer.isBlockedPrefix(prefixRaw) {
                return nil
            }
        }

        if let relationKey = AttributeNormalizer.resolveChineseRelationPrefix(normalizedColon) {
            return relationKey
        }

        return AttributeNormalizer.canonicalAliasMap[headLower] ?? trimmed
    }

    private enum AttributeNormalizer {
        static let timeModifierPrefixes: [String] = [
            "当前", "目前", "最新", "眼下", "现在", "近期", "短期", "阶段性", "临时",
            "current_", "current ", "latest_", "latest ", "recent_", "recent ",
        ]

        static let blockedTransientTokens: Set<String> = [
            "action", "actions", "behavior", "behaviour", "event", "events",
            "dialogue", "speech", "utterance", "quote", "action_log",
            "行动", "动作", "行为", "举动", "台词", "对话", "言语", "事件", "经过", "情节", "剧情", "反应",
        ]

        static let scopedPrefixMap: [String: String] = buildAliasMap([
            (StandardAttribute.relation, ["relation", "relationship", "关系", "人际", "人际关系"]),
            (StandardAttribute.possession, ["possession", "item", "inventory", "holding", "持有", "持有物", "携带", "随身", "道具"]),
            (StandardAttribute.condition, ["condition", "health", "injury", "wound", "mood", "伤势", "情绪", "身体", "身体状态", "心境"]),
            ("custom", ["custom", "自定义"]),
            ("memory", ["memory", "往事"]),
        ])

        static let canonicalAliasMap: [String: String] = buildAliasMap([
            (StandardAttribute.location, ["location", "place", "whereabouts", "position", "位置", "地点", "所在", "所在地", "所在位置", "去向", "身处", "方位"]),
            (StandardAttribute.goal, ["goal", "objective", "target", "aim", "intention", "plan", "目标", "目的", "意图", "打算", "计划", "心念", "心念目标", "诉求"]),
            (StandardAttribute.status, ["status", "state", "situation", "circumstance", "状态", "现状", "处境", "近况", "境况", "眼下状态", "局势"]),
            (StandardAttribute.condition, ["condition", "health", "injury", "wound", "mood", "emotion", "伤势", "身体", "身体状态", "健康", "情绪", "心境", "伤情", "精神状态"]),
            (StandardAttribute.possession, ["possession", "possessions", "item", "items", "inventory", "equipment", "holding", "carried", "持有", "持有物", "携带", "随身", "随身物品", "道具", "物品", "武器", "装备"]),
            (StandardAttribute.owner, ["owner", "holder", "ownership", "归属", "持有者", "所属", "主人", "所有权"]),
            ("layout", ["layout", "structure", "格局", "布局", "构造", "结构", "空间布局"]),
            ("atmosphere", ["atmosphere", "ambience", "vibe", "氛围", "环境", "气息", "气氛"]),
            ("access", ["access", "entrance", "restriction", "准入", "出入", "限制", "入口", "通行"]),
            ("capability", ["capability", "ability", "use", "usage", "function", "effect", "用途", "功能", "功用", "能力", "效果", "作用"]),
            ("cost", ["cost", "price", "side_effect", "drawback", "代价", "消耗", "副作用", "损耗", "限制条件"]),
            ("rule", ["rule", "rules", "law", "principle", "规则", "铁律", "法则", "机制"]),
            ("faction", ["faction", "organization", "sect", "势力", "阵营", "宗门", "组织"]),
            ("history", ["history", "origin", "background", "历史", "渊源", "由来", "背景"]),
            ("exception", ["exception", "exceptions", "weakness", "例外", "破例", "弱点"]),
            (StandardAttribute.relation, ["relation", "relationship", "关系", "人际", "人际关系"]),
            (StandardAttribute.lore, ["lore", "设定", "世界观"]),
        ])

        private static func buildAliasMap(_ specs: [(canonical: String, aliases: [String])]) -> [String: String] {
            specs.reduce(into: [:]) { map, spec in
                for alias in spec.aliases {
                    map[alias] = spec.canonical
                }
            }
        }

        static func stripTimeModifiers(_ raw: String) -> String {
            var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            var matched = true
            while matched {
                matched = false
                let lower = result.lowercased()
                for prefix in timeModifierPrefixes where lower.hasPrefix(prefix) && result.count > prefix.count {
                    result = String(result.dropFirst(prefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    matched = true
                    break
                }
            }
            return result
        }

        static func isBlockedPrefix(_ prefixRaw: String) -> Bool {
            blockedTransientTokens.contains(stripTimeModifiers(prefixRaw).lowercased())
        }

        static func resolveScopedAttribute(
            prefixRaw: String,
            bodyRaw: String,
            fallback: String
        ) -> String? {
            let prefixLower = stripTimeModifiers(prefixRaw).lowercased()
            guard !blockedTransientTokens.contains(prefixLower),
                  let canonicalPrefix = scopedPrefixMap[prefixLower] else {
                return nil
            }
            if bodyRaw.isEmpty {
                return (canonicalPrefix == "custom" || canonicalPrefix == "memory")
                    ? fallback
                    : canonicalPrefix
            }
            return "\(canonicalPrefix):\(bodyRaw)"
        }

        static func resolveChineseRelationPrefix(_ normalized: String) -> String? {
            if normalized.hasPrefix("与"), normalized.hasSuffix("关系"), normalized.count >= 4 {
                let target = String(normalized.dropFirst().dropLast(2))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return target.isEmpty ? nil : "relation:\(target)"
            }
            if normalized.hasPrefix("对"), !normalized.contains(":"), normalized.count >= 3 {
                let target = String(normalized.dropFirst())
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return (!target.isEmpty && target.count <= 16) ? "relation:\(target)" : nil
            }
            return nil
        }
    }

    init(
        id: String = UUID().uuidString,
        entityID: String,
        attribute: String,
        value: String,
        nodeID: String,
        authority: AuthorityRank = .canonProseQuote,
        supersedesEventID: String? = nil,
        quoteAnchor: TextSpanAnchor? = nil,
        isRetracted: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.entityID = entityID
        self.attribute = attribute
        self.value = value
        self.nodeID = nodeID
        self.authority = authority
        self.supersedesEventID = supersedesEventID
        self.quoteAnchor = quoteAnchor
        self.isRetracted = isRetracted
        self.createdAt = createdAt
    }
}

/// 角色私有认知状态：与全局客观事实隔离存储，用于约束特定视角下的知情范围与信息差。
struct EpistemicBelief: Identifiable, Codable, Hashable {
    var id: String
    var characterID: String
    var topic: String
    var believedTruth: String
    var knowsSecret: Bool
    var authority: AuthorityRank
    var updatedAtNodeID: String
    var quoteAnchor: TextSpanAnchor?
    /// 指向被本条认知覆盖或撤回的上一条认知记录，用于随时间线演进且不留双份残影。
    var supersedesBeliefID: String?
    /// 为 true 时表示该信息差已公开或不再成立，归约后从活跃认知表移出。
    var isRetracted: Bool
    var updatedAt: Date

    var slotKey: String { "\(characterID)\u{1F}\(topic)" }

    init(
        id: String = UUID().uuidString,
        characterID: String,
        topic: String,
        believedTruth: String,
        knowsSecret: Bool,
        authority: AuthorityRank = .canonProseQuote,
        updatedAtNodeID: String,
        quoteAnchor: TextSpanAnchor? = nil,
        supersedesBeliefID: String? = nil,
        isRetracted: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.characterID = characterID
        self.topic = topic
        self.believedTruth = believedTruth
        self.knowsSecret = knowsSecret
        self.authority = authority
        self.updatedAtNodeID = updatedAtNodeID
        self.quoteAnchor = quoteAnchor
        self.supersedesBeliefID = supersedesBeliefID
        self.isRetracted = isRetracted
        self.updatedAt = updatedAt
    }
}

/// 前瞻伏笔生命周期状态，分离「埋设待发」「条件就绪」「已写入场」与「终态」。
enum ThreadLifecycle: String, Codable, Hashable {
    case pending
    case ready
    case enacted
    case satisfied
    case invalidated

    var isTerminal: Bool {
        self == .satisfied || self == .invalidated
    }

    var displayName: String {
        switch self {
        case .pending: return "埋设待发"
        case .ready: return "待回收"
        case .enacted: return "推进中"
        case .satisfied: return "已回收"
        case .invalidated: return "已作废"
        }
    }
}

/// 伏笔触发模式：`.once` 在进入 `.enacted` 后锁定，避免被重复兑现。
enum RecurrenceKind: String, Codable, Hashable {
    case once
    case recurring
}

/// 前瞻伏笔条目：记录触发线索、目标跨度、证据锚点与生命周期状态。
struct ProspectiveThread: Identifiable, Codable, Hashable {
    var id: String
    var goal: String
    var activationCue: String
    var recurrence: RecurrenceKind
    var relatedEntityIDs: [String]
    var intendedHorizonNodeOffset: Int?
    var evidenceAnchors: [TextSpanAnchor]
    var state: ThreadLifecycle
    var authority: AuthorityRank
    var plantedAtNodeID: String
    var updatedAtNodeID: String
    var updatedAt: Date

    init(
        id: String = UUID().uuidString,
        goal: String,
        activationCue: String = "",
        recurrence: RecurrenceKind = .once,
        relatedEntityIDs: [String] = [],
        intendedHorizonNodeOffset: Int? = nil,
        evidenceAnchors: [TextSpanAnchor] = [],
        state: ThreadLifecycle = .pending,
        authority: AuthorityRank = .canonProseQuote,
        plantedAtNodeID: String = "root",
        updatedAtNodeID: String = "root",
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.goal = goal
        self.activationCue = activationCue
        self.recurrence = recurrence
        self.relatedEntityIDs = relatedEntityIDs
        self.intendedHorizonNodeOffset = intendedHorizonNodeOffset
        self.evidenceAnchors = evidenceAnchors
        self.state = state
        self.authority = authority
        self.plantedAtNodeID = plantedAtNodeID
        self.updatedAtNodeID = updatedAtNodeID
        self.updatedAt = updatedAt
    }
}

