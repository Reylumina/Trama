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
        static let location = FactAttribute.Key.location
        static let possession = FactAttribute.Key.possession
        static let condition = FactAttribute.Key.condition
        static let relation = FactAttribute.Key.relation
        static let lore = FactAttribute.Key.lore
        static let goal = FactAttribute.Key.goal
        static let personality = FactAttribute.Key.personality
        static let status = FactAttribute.Key.status
        static let owner = FactAttribute.Key.owner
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

    var slotKey: String { SlotKey.make(ownerID: entityID, attribute: attribute) }

    /// 规范化动态事实属性槽位：拦截瞬时动作/流水账字段，并将中英文同义属性归一至稳定键名以实现时间线覆写。
    static func canonicalAttribute(
        _ raw: String,
        entityKind: EntityKind? = nil
    ) -> String? {
        FactAttribute.canonical(raw, entityKind: entityKind)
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

    var slotKey: String { SlotKey.make(ownerID: characterID, attribute: topic) }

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

