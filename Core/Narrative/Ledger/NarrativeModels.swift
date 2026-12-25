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
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalizedColon = trimmed.replacingOccurrences(of: "：", with: ":")

        func stripTimeModifiers(_ s: String) -> String {
            let prefixes = [
                "当前", "目前", "最新", "眼下", "现在", "近期", "短期", "阶段性", "临时",
                "current_", "current ", "latest_", "latest ", "recent_", "recent ",
            ]
            var result = s.trimmingCharacters(in: .whitespacesAndNewlines)
            var matched = true
            while matched {
                matched = false
                let lower = result.lowercased()
                for prefix in prefixes where lower.hasPrefix(prefix) && result.count > prefix.count {
                    result = String(result.dropFirst(prefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    matched = true
                    break
                }
            }
            return result
        }

        let blockedTransientTokens: Set<String> = [
            "action", "actions", "behavior", "behaviour", "event", "events",
            "dialogue", "speech", "utterance", "quote", "action_log",
            "行动", "动作", "行为", "举动", "台词", "对话", "言语", "事件", "经过", "情节", "剧情", "反应",
        ]

        let headLower = stripTimeModifiers(normalizedColon).lowercased()
        if blockedTransientTokens.contains(headLower) || blockedTransientTokens.contains(trimmed.lowercased()) {
            return nil
        }

        if let colonIndex = normalizedColon.firstIndex(of: ":") {
            let prefixRaw = String(normalizedColon[..<colonIndex])
            let bodyRaw = String(normalizedColon[normalizedColon.index(after: colonIndex)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let prefixLower = stripTimeModifiers(prefixRaw).lowercased()
            if blockedTransientTokens.contains(prefixLower) {
                return nil
            }
            switch prefixLower {
            case "relation", "relationship", "关系", "人际", "人际关系":
                return bodyRaw.isEmpty ? StandardAttribute.relation : "relation:\(bodyRaw)"
            case "possession", "item", "inventory", "holding", "持有", "持有物", "携带", "随身", "道具":
                return bodyRaw.isEmpty ? StandardAttribute.possession : "possession:\(bodyRaw)"
            case "condition", "health", "injury", "wound", "mood", "伤势", "情绪", "身体", "身体状态", "心境":
                return bodyRaw.isEmpty ? StandardAttribute.condition : "condition:\(bodyRaw)"
            case "custom", "自定义":
                return bodyRaw.isEmpty ? trimmed : "custom:\(bodyRaw)"
            case "memory", "往事":
                return bodyRaw.isEmpty ? trimmed : "memory:\(bodyRaw)"
            default:
                break
            }
        }

        if normalizedColon.hasPrefix("与"), normalizedColon.hasSuffix("关系"), normalizedColon.count >= 4 {
            let target = String(normalizedColon.dropFirst().dropLast(2))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !target.isEmpty {
                return "relation:\(target)"
            }
        }
        if normalizedColon.hasPrefix("对"), !normalizedColon.contains(":"), normalizedColon.count >= 3 {
            let target = String(normalizedColon.dropFirst())
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !target.isEmpty && target.count <= 16 {
                return "relation:\(target)"
            }
        }

        let cleanKey = stripTimeModifiers(normalizedColon).lowercased()
        switch cleanKey {
        case "location", "place", "whereabouts", "position",
             "位置", "地点", "所在", "所在地", "所在位置", "去向", "身处", "方位":
            return StandardAttribute.location
        case "goal", "objective", "target", "aim", "intention", "plan",
             "目标", "目的", "意图", "打算", "计划", "心念", "心念目标", "诉求":
            return StandardAttribute.goal
        case "status", "state", "situation", "circumstance",
             "状态", "现状", "处境", "近况", "境况", "眼下状态", "局势":
            return StandardAttribute.status
        case "condition", "health", "injury", "wound", "mood", "emotion",
             "伤势", "身体", "身体状态", "健康", "情绪", "心境", "伤情", "精神状态":
            return StandardAttribute.condition
        case "possession", "possessions", "item", "items", "inventory", "equipment", "holding", "carried",
             "持有", "持有物", "携带", "随身", "随身物品", "道具", "物品", "武器", "装备":
            return StandardAttribute.possession
        case "owner", "holder", "ownership",
             "归属", "持有者", "所属", "主人", "所有权":
            return StandardAttribute.owner
        case "layout", "structure",
             "格局", "布局", "构造", "结构", "空间布局":
            return "layout"
        case "atmosphere", "ambience", "vibe",
             "氛围", "环境", "气息", "气氛":
            return "atmosphere"
        case "access", "entrance", "restriction",
             "准入", "出入", "限制", "入口", "通行":
            return "access"
        case "capability", "ability", "use", "usage", "function", "effect",
             "用途", "功能", "功用", "能力", "效果", "作用":
            return "capability"
        case "cost", "price", "side_effect", "drawback",
             "代价", "消耗", "副作用", "损耗", "限制条件":
            return "cost"
        case "rule", "rules", "law", "principle",
             "规则", "铁律", "法则", "机制":
            return "rule"
        case "faction", "organization", "sect",
             "势力", "阵营", "宗门", "组织":
            return "faction"
        case "history", "origin", "background",
             "历史", "渊源", "由来", "背景":
            return "history"
        case "exception", "exceptions", "weakness",
             "例外", "破例", "弱点":
            return "exception"
        case "relation", "relationship",
             "关系", "人际", "人际关系":
            return StandardAttribute.relation
        case "lore", "设定", "世界观":
            return StandardAttribute.lore
        default:
            _ = entityKind
            return trimmed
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

