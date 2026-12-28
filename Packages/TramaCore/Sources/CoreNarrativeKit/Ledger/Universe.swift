import Foundation

/// 宇宙层：跨书项目共享的设定、预设与技能。
///
/// 世界数据仅作用于单一书稿，宇宙资料属于全局（`AppSettings.universeEntries`），
/// 每本书通过 `ProjectPayload.enabledUniverseEntryIDs` 单独选择启用项。
public struct UniverseEntry: Identifiable, Codable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        /// 全局预设：一段通用的写作/讨论前提。
        case preset
        /// 共享世界书：可被多本书同时引用的设定。
        case worldbook
        /// Skill：一段可复用的指令模板。
        case skill

        public var id: String { rawValue }

        public var displayName: String {
            switch self {
            case .preset: return "全局预设"
            case .worldbook: return "共享世界书"
            case .skill: return "Skill"
            }
        }
    }

    public var id: String
    public var title: String
    public var body: String
    public var kind: Kind
    /// 全局开关：关闭后所有书稿均不再注入；单本书稿的启用状态仍独立保留。
    public var enabled: Bool
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        title: String,
        body: String = "",
        kind: Kind = .worldbook,
        enabled: Bool = true,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.kind = kind
        self.enabled = enabled
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        body = try container.decodeIfPresent(String.self, forKey: .body) ?? ""
        kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? .worldbook
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}
