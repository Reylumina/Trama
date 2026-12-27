import Foundation

/// 客观事实属性的作用域前缀。
public enum FactAttributeScope: String, Codable, Hashable, CaseIterable, Sendable {
    case relation
    case possession
    case condition
    case custom
    case memory
}

/// 槽位键：以 `ownerID\u{1F}attribute` 编码，保持既有字典与 JSON 键格式。
public struct SlotKey: Codable, Hashable, CustomStringConvertible, Sendable {
    public static let separator: Character = "\u{1F}"

    public let ownerID: String
    public let attribute: String

    public init(ownerID: String, attribute: String) {
        self.ownerID = ownerID
        self.attribute = attribute
    }

    public init?(rawValue: String) {
        guard let separatorIndex = rawValue.firstIndex(of: Self.separator) else { return nil }
        self.ownerID = String(rawValue[..<separatorIndex])
        self.attribute = String(rawValue[rawValue.index(after: separatorIndex)...])
    }

    public var rawValue: String {
        "\(ownerID)\(Self.separator)\(attribute)"
    }

    public var description: String { rawValue }

    public static func make(ownerID: String, attribute: String) -> String {
        SlotKey(ownerID: ownerID, attribute: attribute).rawValue
    }
}

/// 事实属性单源描述表：统一规范键名、中文展示名、作用域前缀与别名归一。
public enum FactAttribute {
    public enum Key {
        public static let location = "location"
        public static let possession = "possession"
        public static let condition = "condition"
        public static let relation = "relation"
        public static let lore = "lore"
        public static let goal = "goal"
        public static let personality = "personality"
        public static let status = "status"
        public static let owner = "owner"
        public static let layout = "layout"
        public static let atmosphere = "atmosphere"
        public static let access = "access"
        public static let capability = "capability"
        public static let cost = "cost"
        public static let rule = "rule"
        public static let faction = "faction"
        public static let history = "history"
        public static let exception = "exception"
    }

    public struct Descriptor: Sendable {
        public let key: String
        public let displayName: String
        public let humanLabel: String
        public let aliases: [String]
    }

    public static let descriptors: [Descriptor] = [
        Descriptor(
            key: Key.location,
            displayName: "位置",
            humanLabel: "所在",
            aliases: ["location", "place", "whereabouts", "position", "位置", "地点", "所在", "所在地", "所在位置", "去向", "身处", "方位"]
        ),
        Descriptor(
            key: Key.goal,
            displayName: "目标",
            humanLabel: "心念目标",
            aliases: ["goal", "objective", "target", "aim", "intention", "plan", "目标", "目的", "意图", "打算", "计划", "心念", "心念目标", "诉求"]
        ),
        Descriptor(
            key: Key.status,
            displayName: "现状",
            humanLabel: "眼下状态",
            aliases: ["status", "state", "situation", "circumstance", "状态", "现状", "处境", "近况", "境况", "眼下状态", "局势"]
        ),
        Descriptor(
            key: Key.condition,
            displayName: "状态",
            humanLabel: "近况",
            aliases: ["condition", "health", "injury", "wound", "mood", "emotion", "伤势", "身体", "身体状态", "健康", "情绪", "心境", "伤情", "精神状态"]
        ),
        Descriptor(
            key: Key.possession,
            displayName: "持有",
            humanLabel: "持有",
            aliases: ["possession", "possessions", "item", "items", "inventory", "equipment", "holding", "carried", "持有", "持有物", "携带", "随身", "随身物品", "道具", "物品", "武器", "装备"]
        ),
        Descriptor(
            key: Key.relation,
            displayName: "关系",
            humanLabel: "人际",
            aliases: ["relation", "relationship", "关系", "人际", "人际关系"]
        ),
        Descriptor(
            key: Key.owner,
            displayName: "归属",
            humanLabel: "归属",
            aliases: ["owner", "holder", "ownership", "归属", "持有者", "所属", "主人", "所有权"]
        ),
        Descriptor(
            key: Key.lore,
            displayName: "设定",
            humanLabel: "设定",
            aliases: ["lore", "设定", "世界观"]
        ),
        Descriptor(
            key: Key.personality,
            displayName: "性情",
            humanLabel: "性情",
            aliases: ["personality", "性情", "性格"]
        ),
        Descriptor(
            key: Key.layout,
            displayName: "格局",
            humanLabel: "格局",
            aliases: ["layout", "structure", "格局", "布局", "构造", "结构", "空间布局"]
        ),
        Descriptor(
            key: Key.atmosphere,
            displayName: "氛围",
            humanLabel: "氛围",
            aliases: ["atmosphere", "ambience", "vibe", "氛围", "环境", "气息", "气氛"]
        ),
        Descriptor(
            key: Key.access,
            displayName: "准入",
            humanLabel: "出入",
            aliases: ["access", "entrance", "restriction", "准入", "出入", "限制", "入口", "通行"]
        ),
        Descriptor(
            key: Key.capability,
            displayName: "用途",
            humanLabel: "功用",
            aliases: ["capability", "ability", "use", "usage", "function", "effect", "用途", "功能", "功用", "能力", "效果", "作用"]
        ),
        Descriptor(
            key: Key.cost,
            displayName: "代价",
            humanLabel: "代价",
            aliases: ["cost", "price", "side_effect", "drawback", "代价", "消耗", "副作用", "损耗", "限制条件"]
        ),
        Descriptor(
            key: Key.rule,
            displayName: "规则",
            humanLabel: "铁律",
            aliases: ["rule", "rules", "law", "principle", "规则", "铁律", "法则", "机制"]
        ),
        Descriptor(
            key: Key.faction,
            displayName: "势力",
            humanLabel: "势力",
            aliases: ["faction", "organization", "sect", "势力", "阵营", "宗门", "组织"]
        ),
        Descriptor(
            key: Key.history,
            displayName: "历史",
            humanLabel: "渊源",
            aliases: ["history", "origin", "background", "历史", "渊源", "由来", "背景"]
        ),
        Descriptor(
            key: Key.exception,
            displayName: "例外",
            humanLabel: "例外",
            aliases: ["exception", "exceptions", "weakness", "例外", "破例", "弱点"]
        ),
    ]

    private struct ScopeDescriptor {
        let scope: FactAttributeScope
        let aliases: [String]
    }

    private static let scopeDescriptors: [ScopeDescriptor] = [
        ScopeDescriptor(
            scope: .relation,
            aliases: ["relation", "relationship", "关系", "人际", "人际关系"]
        ),
        ScopeDescriptor(
            scope: .possession,
            aliases: ["possession", "item", "inventory", "holding", "持有", "持有物", "携带", "随身", "道具"]
        ),
        ScopeDescriptor(
            scope: .condition,
            aliases: ["condition", "health", "injury", "wound", "mood", "伤势", "情绪", "身体", "身体状态", "心境"]
        ),
        ScopeDescriptor(
            scope: .custom,
            aliases: ["custom", "自定义"]
        ),
        ScopeDescriptor(
            scope: .memory,
            aliases: ["memory", "往事"]
        ),
    ]

    private static let timeModifierPrefixes: [String] = [
        "当前", "目前", "最新", "眼下", "现在", "近期", "短期", "阶段性", "临时",
        "current_", "current ", "latest_", "latest ", "recent_", "recent ",
    ]

    private static let blockedTransientTokens: Set<String> = [
        "action", "actions", "behavior", "behaviour", "event", "events",
        "dialogue", "speech", "utterance", "quote", "action_log",
        "行动", "动作", "行为", "举动", "台词", "对话", "言语", "事件", "经过", "情节", "剧情", "反应",
    ]

    private static let descriptorsByKey: [String: Descriptor] = {
        var map: [String: Descriptor] = [:]
        for descriptor in descriptors {
            map[descriptor.key.lowercased()] = descriptor
        }
        return map
    }()

    private static let canonicalAliasMap: [String: String] = {
        var map: [String: String] = [:]
        for descriptor in descriptors {
            map[descriptor.key.lowercased()] = descriptor.key
            for alias in descriptor.aliases {
                map[alias.lowercased()] = descriptor.key
            }
        }
        return map
    }()

    private static let scopedPrefixMap: [String: FactAttributeScope] = {
        var map: [String: FactAttributeScope] = [:]
        for descriptor in scopeDescriptors {
            for alias in descriptor.aliases {
                map[alias.lowercased()] = descriptor.scope
            }
        }
        return map
    }()

    /// 将动态事实属性归一到稳定键名；瞬时动作类字段返回 `nil`。
    public static func canonical(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalizedColon = trimmed.replacingOccurrences(of: "：", with: ":")

        let headLower = stripTimeModifiers(normalizedColon).lowercased()
        if blockedTransientTokens.contains(headLower)
            || blockedTransientTokens.contains(trimmed.lowercased()) {
            return nil
        }

        if let colonIndex = normalizedColon.firstIndex(of: ":") {
            let prefixRaw = String(normalizedColon[..<colonIndex])
            let bodyRaw = String(normalizedColon[normalizedColon.index(after: colonIndex)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let scope = resolveScopedPrefix(prefixRaw) {
                if bodyRaw.isEmpty {
                    return (scope == .custom || scope == .memory) ? trimmed : scope.rawValue
                }
                return "\(scope.rawValue):\(bodyRaw)"
            }
            if isBlockedPrefix(prefixRaw) {
                return nil
            }
        }

        if let relationKey = resolveChineseRelationPrefix(normalizedColon) {
            return relationKey
        }

        return canonicalAliasMap[headLower] ?? trimmed
    }

    /// 面向上下文与提示词的中文属性标签。
    public static func localized(_ raw: String) -> String {
        display(raw, human: false)
    }

    /// 面向世界档案界面的自然中文属性标签。
    public static func humanLabel(_ raw: String) -> String {
        display(raw, human: true)
    }

    /// 提取作用域前缀后的属性正文；无前缀时返回去除空白的原值。
    public static func body(of raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.replacingOccurrences(of: "：", with: ":")
        guard let colonIndex = normalized.firstIndex(of: ":") else { return trimmed }
        return String(normalized[normalized.index(after: colonIndex)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func display(_ raw: String, human: Bool) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.replacingOccurrences(of: "：", with: ":")
        if let colonIndex = normalized.firstIndex(of: ":") {
            let prefixRaw = String(normalized[..<colonIndex])
            let target = String(normalized[normalized.index(after: colonIndex)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let scope = resolveScopedPrefix(prefixRaw) {
                switch scope {
                case .relation:
                    if target.isEmpty { return human ? "人际" : "关系" }
                    return human ? "对\(target)" : "与\(target)关系"
                case .possession:
                    return target.isEmpty ? "持有" : "持有·\(target)"
                case .condition:
                    let label = human ? "近况" : "状态"
                    return target.isEmpty ? label : "\(label)·\(target)"
                case .custom:
                    return target.isEmpty ? "补充设定" : target
                case .memory:
                    return "往事"
                }
            }
        }
        if let descriptor = descriptorsByKey[trimmed.lowercased()] {
            return human ? descriptor.humanLabel : descriptor.displayName
        }
        return trimmed
    }

    private static func stripTimeModifiers(_ raw: String) -> String {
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

    private static func isBlockedPrefix(_ prefixRaw: String) -> Bool {
        blockedTransientTokens.contains(stripTimeModifiers(prefixRaw).lowercased())
    }

    private static func resolveScopedPrefix(_ prefixRaw: String) -> FactAttributeScope? {
        let prefixLower = stripTimeModifiers(prefixRaw).lowercased()
        guard !blockedTransientTokens.contains(prefixLower) else { return nil }
        return scopedPrefixMap[prefixLower]
    }

    private static func resolveChineseRelationPrefix(_ normalized: String) -> String? {
        if normalized.hasPrefix("与"), normalized.hasSuffix("关系"), normalized.count >= 4 {
            let target = String(normalized.dropFirst().dropLast(2))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return target.isEmpty ? nil : "\(FactAttributeScope.relation.rawValue):\(target)"
        }
        guard normalized.hasPrefix("对"), normalized.count >= 3 else { return nil }
        if normalized.hasPrefix("对:") {
            let target = String(normalized.dropFirst(2))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (!target.isEmpty && target.count <= 16)
                ? "\(FactAttributeScope.relation.rawValue):\(target)"
                : nil
        }
        let relationSuffixes = ["的态度", "的看法", "的关系", "关系"]
        for suffix in relationSuffixes where normalized.hasSuffix(suffix) {
            let body = normalized.dropFirst().dropLast(suffix.count)
            let target = String(body).trimmingCharacters(in: .whitespacesAndNewlines)
            if !target.isEmpty, target.count <= 16 {
                return "\(FactAttributeScope.relation.rawValue):\(target)"
            }
        }
        return nil
    }
}
