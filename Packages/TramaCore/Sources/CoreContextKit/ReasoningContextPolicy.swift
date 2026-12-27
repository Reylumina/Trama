import Foundation

/// 历史思维链在多轮对话中的回灌策略。
public enum ReasoningContextPolicy: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case none
    case recentTwo
    case all

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return "不回灌历史"
        case .recentTwo: return "最近 2 轮"
        case .all: return "全部保留"
        }
    }
}
